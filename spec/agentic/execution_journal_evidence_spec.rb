# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# ADR-025 point 3: what each task ran with, what it cost, and which model a
# failure ran on, all on the journal and back out through replay.
RSpec.describe Agentic::ExecutionJournal, "assembly evidence" do
  let(:dir) { Dir.mktmpdir("agentic_journal_evidence") }
  let(:path) { File.join(dir, "run.jsonl") }
  let(:journal) { described_class.new(path: path) }
  let(:composition) { Agentic::Composition.new(capabilities: [{name: "text_generation", version: "1.0.0"}], model: "gpt-4o-mini") }
  let(:choice) do
    Agentic::AssemblyChoice.new(composition: composition, signature: "writer:text_generation",
      chosen_by: "default", reason: "no evidence for writer:text_generation; default order")
  end

  after { FileUtils.remove_entry(dir) }

  def lines
    File.readlines(path).map { |line| JSON.parse(line) }
  end

  def run_with(agent)
    orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
    task = Agentic::Task.new(description: "Write it", agent_spec: {"instructions" => "test"}, input: {})
    orchestrator.add_task(task)
    orchestrator.execute_plan(->(_task) { agent })
    [orchestrator, task]
  end

  def assembled_agent(&execute)
    Agentic::Agent.build.tap do |agent|
      agent.assembly = choice
      allow(agent).to receive(:execute, &execute)
    end
  end

  it "records agent_built for an assembled agent and replays it with the attempt" do
    stats = Agentic::GenerationStats.new(id: "g", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, model: "gpt-4o-mini", cost: 0.0004)
    agent = assembled_agent { "done" }
    allow(agent).to receive(:last_stats).and_return(stats)

    orchestrator, task = run_with(agent)

    built = lines.find { |l| l["event"] == "agent_built" }
    expect(built).to include(
      "task_id" => task.id, "description" => "Write it", "composition_id" => composition.id,
      "signature" => "writer:text_generation", "chosen_by" => "default",
      "reason" => "no evidence for writer:text_generation; default order"
    )
    expect(built["composition"]).to eq(JSON.parse(JSON.generate(composition.to_h)))

    state = described_class.replay(path: path)
    attempt = state.attempts.first
    expect(state.attempts.size).to eq(1)
    expect(attempt).to have_attributes(task_id: task.id, number: 1, plan_id: orchestrator.plan_id, event: "task_succeeded")
    expect(attempt.build).to include(composition_id: composition.id, chosen_by: "default")
    expect(Agentic::Composition.from_h(attempt.build[:composition]).id).to eq(composition.id)
    expect(attempt.outcome).to include(completed: true, truncated: false)
    expect(state.plans).to eq(orchestrator.plan_id => [task.id])
    expect(state.costs).to eq(task.id => 0.0004)
    expect(state.total_cost).to eq(0.0004)
    expect(lines.find { |l| l["event"] == "task_succeeded" }).to include("cost" => 0.0004)
  end

  it "writes no agent_built line for agents assembly didn't pick" do
    run_with(double("Agent", execute: "done"))

    expect(lines.map { |l| l["event"] }).not_to include("agent_built")
    expect(described_class.replay(path: path).attempts.map(&:build)).to eq([nil])
  end

  it "records the configured model on task_failed when the provider never answered" do
    agent = assembled_agent { raise Agentic::Errors::LlmError, "400 bad request" }
    allow(agent).to receive(:model).and_return("gpt-4o-mini")

    _, task = run_with(agent)

    failed = lines.find { |l| l["event"] == "task_failed" }
    expect(failed).to include("model" => "gpt-4o-mini")
    expect(failed.keys).not_to include("cost")
    state = described_class.replay(path: path)
    expect(state.models[task.id]).to eq("gpt-4o-mini")
    expect(state.costs).to be_empty
    expect(state.total_cost).to be_nil
  end

  it "records the cost of a failed attempt that reached the model" do
    stats = Agentic::GenerationStats.new(id: "g", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, model: "gpt-4o-mini-2024-07-18", cost: 0.001)
    agent = assembled_agent { raise Agentic::Errors::LlmParseError, "not JSON" }
    allow(agent).to receive(:last_stats).and_return(stats)

    run_with(agent)

    expect(lines.find { |l| l["event"] == "task_failed" }).to include("model" => "gpt-4o-mini-2024-07-18", "cost" => 0.001)
  end

  it "never journals an unknown cost as zero" do
    stats = Agentic::GenerationStats.new(id: "g", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, model: "local")
    agent = assembled_agent { "done" }
    allow(agent).to receive(:last_stats).and_return(stats)

    run_with(agent)

    expect(lines.find { |l| l["event"] == "task_succeeded" }.keys).not_to include("cost")
  end

  it "splits a journal appended by several runs into plans, leaving a torn tail out" do
    journal.record(:task_started, task_id: "a", description: "one")
    journal.record(:task_succeeded, task_id: "a", description: "one", output: "x")
    journal.record(:plan_completed, plan_id: "p1", status: "completed")
    journal.record(:agent_built, task_id: "b", description: "one", composition_id: "c", signature: "s", chosen_by: "default", reason: "r")
    journal.record(:task_failed, task_id: "b", description: "one", error: "boom", cost: 0.5)
    journal.record(:task_failed, task_id: "b", description: "one", error: "boom", cost: 0.25)
    journal.record(:plan_completed, plan_id: "p2", status: "failed")
    journal.record(:task_started, task_id: "c", description: "torn")

    state = described_class.replay(path: path)

    expect(state.plans).to eq("p1" => ["a"], "p2" => ["b"])
    expect(state.costs).to eq("b" => 0.75)
  end

  # ADR-027 point 9
  it "gives every line a stable id and drops a repeated line before summing" do
    journal.record(:agent_built, task_id: "t", description: "d", composition_id: "c", signature: "s", chosen_by: "default", reason: "r")
    journal.record(:task_succeeded, task_id: "t", description: "d", output: "x", cost: 0.5)
    journal.record(:plan_completed, plan_id: "p", status: "completed")
    File.write(path, File.readlines(path).flat_map { |l| l.include?("task_succeeded") ? [l, l] : [l] }.join)

    state = described_class.replay(path: path)

    expect(lines.map { |l| l["id"] }.uniq.size).to eq(3)
    expect(state.events.size).to eq(3)
    expect(state.costs).to eq("t" => 0.5)
    expect(state.attempts.size).to eq(1)
  end

  it "keeps every attempt of a retried task, each with the agent_built it ran under (ADR-027 point 7)" do
    journal.record(:agent_built, task_id: "t", description: "d", composition_id: "a", signature: "s", chosen_by: "default", reason: "r")
    journal.record(:task_failed, task_id: "t", description: "d", error: "boom")
    journal.record(:agent_built, task_id: "t", description: "d", composition_id: "b", signature: "s", chosen_by: "evidence", reason: "r")
    journal.record(:task_succeeded, task_id: "t", description: "d", output: "x")
    journal.record(:plan_completed, plan_id: "p", status: "completed")

    attempts = described_class.replay(path: path).attempts

    expect(attempts.map { |a| [a.number, a.build[:composition_id], a.event, a.plan_id] })
      .to eq([[1, "a", "task_failed", "p"], [2, "b", "task_succeeded", "p"]])
  end

  it "fails a reply cut off by the output limit, so nothing consumes it, and records every HTTP attempt" do
    stats = Agentic::GenerationStats.new(id: "g", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, finish_reason: "max_tokens")
    agent = assembled_agent { "4 and" }
    allow(agent).to receive(:last_stats).and_return(stats)
    agent.llm_client = double("LlmClient", last_attempts: [{"attempt" => 1, "outcome" => "error"}, {"attempt" => 2, "outcome" => "ok"}])

    run_with(agent)

    expect(lines.map { |l| l["event"] }).not_to include("task_succeeded")
    failed = lines.find { |l| l["event"] == "task_failed" }
    expect(failed).to include("completed" => false, "truncated" => true, "error_type" => "Agentic::Errors::LlmTruncatedError")
    expect(failed["llm_attempts"].map { |a| a["outcome"] }).to eq(%w[error ok])
  end

  it "replays journals from before 0.5 unchanged" do
    File.write(path, [
      {event: "task_started", task_id: "t", description: "old"},
      {event: "task_failed", task_id: "t", description: "old", error: "boom", error_type: "RuntimeError"},
      {event: "plan_completed", plan_id: "p", status: "failed"}
    ].map { |e| JSON.generate(e) }.join("\n") + "\n")

    state = described_class.replay(path: path, mode: :strict)

    expect(state.failed_task_ids).to eq(["t"])
    expect(state.attempts.map(&:build)).to eq([nil])
    expect(state.costs).to be_empty
    expect(state.models).to be_empty
  end
end

RSpec.describe Agentic::ExecutionJournal, "folding at plan_completed" do
  let(:dir) { Dir.mktmpdir("agentic_journal_fold") }
  let(:journal) { described_class.new(path: File.join(dir, "run.jsonl")) }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:choice) do
    Agentic::AssemblyChoice.new(composition: Agentic::Composition.new(model: "m"), signature: "agent:a",
      chosen_by: "default", reason: "r")
  end

  after { FileUtils.remove_entry(dir) }

  def run(hooks)
    agent = Agentic::Agent.build.tap { |a| a.assembly = choice }
    allow(agent).to receive(:execute).and_return("done")
    orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: hooks)
    orchestrator.add_task(Agentic::Task.new(description: "Do", agent_spec: {"instructions" => "x"}, input: {}))
    orchestrator.execute_plan(->(_task) { agent })
  end

  it "folds the finished plan into the ledger as an unjudged trial that moves no score" do
    run(journal.lifecycle_hooks(ledger: ledger))

    expect(ledger.lookup("agent:a")[choice.composition.id]).to have_attributes(runs: 0, successes: 0, unjudged: 1)
    expect(ledger.trials.first).to include("completed" => true, "passed" => nil, "failed" => false, "declined" => false)
  end

  it "does not fold without a ledger" do
    run(journal.lifecycle_hooks)

    expect(File).not_to exist(ledger.path)
  end

  it "logs a failed fold instead of failing the run" do
    File.write(ledger.path, "{damaged")
    allow(Agentic.logger).to receive(:warn)

    result = run(journal.lifecycle_hooks(ledger: ledger))

    expect(result.status).to eq(:completed)
    expect(Agentic.logger).to have_received(:warn).with(/Could not fold .* damaged/)
  end
end
