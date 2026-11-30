# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Agentic::PlanOrchestrator, "when a person denies a tool call" do
  let(:dir) { Dir.mktmpdir }
  let(:journal_path) { File.join(dir, "plan.journal.jsonl") }
  let(:calls) { Hash.new(0) }
  let(:hooks) { [] }

  after { FileUtils.remove_entry(dir) }

  # fetch -> report -> publish, plus an unrelated sidecar task. Every build
  # gets fresh task ids, as a new process would.
  def build(error: Agentic::Errors::ToolDeniedError, on_failure: :skip_dependents, sidecar_error: nil)
    journal = Agentic::ExecutionJournal.new(path: journal_path)
    orchestrator = described_class.new(
      concurrency_limit: 1,
      lifecycle_hooks: journal.lifecycle_hooks(
        task_declined: ->(task:, **) { hooks << [:declined, task.description] },
        after_task_failure: ->(task:, **) { hooks << [:failed, task.description] },
        task_awaiting_human: ->(task:, **) { hooks << [:awaiting, task.description] }
      )
    )
    @tasks = %w[fetch report publish sidecar].to_h do |description|
      [description, Agentic::Task.new(description: description, agent_spec: {"name" => "w", "instructions" => "w"}, input: {})]
    end
    agent = lambda do |task|
      calls[task.description] += 1
      raise error, "denied" if error && task.description == "fetch"
      raise sidecar_error, "broke" if sidecar_error && task.description == "sidecar"
      task.description
    end
    orchestrator.add_task(@tasks["fetch"], [], agent: agent, on_failure: on_failure)
    orchestrator.add_task(@tasks["report"], [@tasks["fetch"].id], agent: agent)
    orchestrator.add_task(@tasks["publish"], [@tasks["report"].id], agent: agent)
    orchestrator.add_task(@tasks["sidecar"], [], agent: agent)
    orchestrator
  end

  def statuses(result)
    @tasks.transform_values { |task| result.task_result(task.id).status }
  end

  let(:declined_statuses) do
    {"fetch" => :declined, "report" => :skipped, "publish" => :skipped, "sidecar" => :completed}
  end

  it "ends :declined without a retry or a new question, and finishes independent work" do
    result = build.execute_plan

    expect(result).to be_declined
    expect(result).not_to be_successful
    expect(statuses(result)).to eq(declined_statuses)
    expect(result.failed_task_results).to be_empty
    expect(result.declined_task_results.keys).to eq([@tasks["fetch"].id])
    expect(@tasks["fetch"].status).to eq(:declined)
    expect(hooks).to eq([[:declined, "fetch"]])
    expect(calls).to eq("fetch" => 1, "sidecar" => 1)
  end

  it "skips dependents even with on_failure: :continue" do
    expect(statuses(build(on_failure: :continue).execute_plan)).to eq(declined_statuses)
  end

  it "reports :partial_failure when another task failed" do
    expect(build(sidecar_error: RuntimeError).execute_plan.status).to eq(:partial_failure)
  end

  it "journals task_declined in place of task_failed" do
    build.execute_plan
    state = Agentic::ExecutionJournal.replay(path: journal_path)

    expect(state.declined.values).to match([include(message: "denied", type: "Agentic::Errors::ToolDeniedError")])
    expect(state.failed_task_ids).to be_empty
    expect(state.awaiting_human).to be_empty
    expect(state.status).to eq(:declined)
    expect(state.events.map { |e| e[:event] }).not_to include("task_failed")
  end

  it "stays declined on every resume, with fresh task ids and an agent that would succeed" do
    build.execute_plan

    2.times do
      state = Agentic::ExecutionJournal.replay(path: journal_path)
      result = build(error: nil, on_failure: :continue).execute_plan(resume_from: state)

      expect(result).to be_declined
      expect(statuses(result)).to eq(declined_statuses)
      expect(@tasks["fetch"].status).to eq(:declined)
    end
    expect(calls).to eq("fetch" => 1, "sidecar" => 1)
    expect(hooks).to eq([[:declined, "fetch"]])
  end

  it "closes an open question when the task is declined" do
    journal = Agentic::ExecutionJournal.new(path: journal_path)
    journal.record(:task_awaiting_human, task_id: "t1", description: "fetch", message: "Allow?")
    journal.record(:task_declined, task_id: "t1", description: "fetch", error: "denied")

    state = Agentic::ExecutionJournal.replay(path: journal_path)
    expect(state.awaiting_human).to be_empty
    expect(state.declined.keys).to eq(["t1"])
  end

  it "rejects a task_declined line without a task id in strict mode" do
    Agentic::ExecutionJournal.new(path: journal_path).record(:task_declined, description: "fetch")

    expect { Agentic::ExecutionJournal.replay(path: journal_path, mode: :strict) }
      .to raise_error(Agentic::Errors::JournalDamagedError)
  end
end
