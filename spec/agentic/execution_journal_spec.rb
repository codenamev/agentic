# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Agentic::ExecutionJournal do
  let(:dir) { Dir.mktmpdir("agentic_journal_test") }
  let(:path) { File.join(dir, "plan.journal.jsonl") }
  let(:journal) { described_class.new(path: path) }

  after { FileUtils.remove_entry(dir) }

  describe "#record" do
    it "appends one JSON line per event" do
      journal.record(:task_started, task_id: "t-1")
      journal.record(:task_succeeded, task_id: "t-1", output: {answer: 42})

      lines = File.readlines(path).map { |line| JSON.parse(line) }
      expect(lines.size).to eq(2)
      expect(lines.first["event"]).to eq("task_started")
      expect(lines.last.dig("output", "answer")).to eq(42)
      expect(lines).to all(have_key("at"))
    end

    it "still lands a line when the payload cannot be serialized" do
      binary = (+"caf\xE9").force_encoding(Encoding::BINARY)
      journal.record(:task_succeeded, task_id: "t-bin", description: "Fetch page", output: {body: binary})

      lines = File.readlines(path)
      expect(lines.size).to eq(1)
      entry = JSON.parse(lines.first)
      expect(entry).to include("event" => "task_succeeded", "task_id" => "t-bin", "description" => "Fetch page")
      expect(entry).to have_key("at")
      expect(entry["payload_error"]).to eq("JSON::GeneratorError")
      expect(entry["payload_inspect"]).to include("t-bin")

      state = described_class.replay(path: path, mode: :strict)
      expect(state.completed_task_ids).to eq(["t-bin"])
    end

    it "survives a payload with a symbol and a string spelling of the same key" do
      journal.record(:task_succeeded, task_id: "t-dup", output: {:k => 1, "k" => 2})

      expect(File.readlines(path).size).to eq(1)
      state = described_class.replay(path: path)
      expect(state.completed_task_ids).to eq(["t-dup"])
    end

    it "is safe under concurrent writers" do
      threads = 8.times.map do |i|
        Thread.new do
          10.times { |j| journal.record(:task_started, task_id: "t-#{i}-#{j}") }
        end
      end
      threads.each(&:join)

      lines = File.readlines(path)
      expect(lines.size).to eq(80)
      expect { lines.each { |line| JSON.parse(line) } }.not_to raise_error
    end
  end

  describe "integration with PlanOrchestrator" do
    let(:agent) { double("Agent", execute: {"result" => "done"}) }
    let(:provider) { double("AgentProvider", get_agent_for_task: agent) }

    it "journals task and plan lifecycle events" do
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      task = Agentic::Task.new(
        description: "Journaled task",
        agent_spec: {"instructions" => "test"},
        input: {}
      )
      orchestrator.add_task(task)

      orchestrator.execute_plan(provider)

      events = File.readlines(path).map { |line| JSON.parse(line).fetch("event") }
      expect(events).to eq(%w[task_started task_succeeded plan_completed])
    end

    it "records the task's token usage on task_succeeded and replays it" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 100, completion_tokens: 50, total_tokens: 150)
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      task = Agentic::Task.new(description: "Costed", agent_spec: {"instructions" => "test"}, input: {})
      orchestrator.add_task(task)

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line).to include("prompt_tokens" => 100, "completion_tokens" => 50, "total_tokens" => 150)
      state = described_class.replay(path: path)
      expect(state.tokens[task.id]).to eq(prompt_tokens: 100, completion_tokens: 50, total_tokens: 150)
      expect(state.total_tokens).to eq(150)
    end

    it "omits token fields when the provider reported no usage" do
      allow(agent).to receive(:last_stats).and_return(Agentic::GenerationStats.from_response({"id" => "gen-2", "choices" => []}))
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      orchestrator.add_task(Agentic::Task.new(description: "Unmetered", agent_spec: {"instructions" => "test"}, input: {}))

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line.keys).not_to include("prompt_tokens", "completion_tokens", "total_tokens")
      expect(described_class.replay(path: path).total_tokens).to be_nil
    end

    it "records the task's cost next to its tokens and replays it" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 100, completion_tokens: 50, total_tokens: 150, cost: 0.00045, cost_complete: true)
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      task = Agentic::Task.new(description: "Priced", agent_spec: {"instructions" => "test"}, input: {})
      orchestrator.add_task(task)

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line).to include("cost" => 0.00045, "cost_complete" => true, "total_tokens" => 150)
      state = described_class.replay(path: path)
      expect(state.costs[task.id]).to eq(cost: 0.00045, cost_complete: true)
      expect(state.total_cost).to eq(0.00045)
      expect(state.total_cost_complete?).to be(true)
    end

    it "flags a partially priced cost as a lower bound on replay" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 10, completion_tokens: 5, total_tokens: 15, cost: 0.0001, cost_complete: false)
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      orchestrator.add_task(Agentic::Task.new(description: "Half priced", agent_spec: {"instructions" => "test"}, input: {}))

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line).to include("cost" => 0.0001, "cost_complete" => false)
      state = described_class.replay(path: path)
      expect(state.total_cost).to eq(0.0001)
      expect(state.total_cost_complete?).to be(false)
    end

    it "omits cost when nothing could be priced, and the total is unknown rather than zero" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 10, completion_tokens: 5, total_tokens: 15)
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      orchestrator.add_task(Agentic::Task.new(description: "Unpriced", agent_spec: {"instructions" => "test"}, input: {}))

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line.keys).not_to include("cost", "cost_complete")
      state = described_class.replay(path: path)
      expect(state.costs).to be_empty
      expect(state.total_cost).to be_nil
      expect(state.total_cost_complete?).to be(false)
    end

    it "treats the total as incomplete when a metered task carried no cost" do
      File.write(path, [
        {event: "task_succeeded", task_id: "a", total_tokens: 15, cost: 0.0002, cost_complete: true},
        {event: "task_succeeded", task_id: "b", total_tokens: 30}
      ].map { |e| JSON.generate(e) }.join("\n") + "\n")

      state = described_class.replay(path: path)

      expect(state.total_cost).to eq(0.0002)
      expect(state.total_cost_complete?).to be(false)
    end

    it "records the model that answered on task_succeeded and replays it" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 10, completion_tokens: 5, total_tokens: 15, model: "gpt-4o-mini-2024-07-18")
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      task = Agentic::Task.new(description: "Modeled", agent_spec: {"instructions" => "test"}, input: {})
      orchestrator.add_task(task)

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line).to include("model" => "gpt-4o-mini-2024-07-18")
      expect(described_class.replay(path: path).models).to eq(task.id => "gpt-4o-mini-2024-07-18")
    end

    it "omits the model when the stats don't name one, and replays older lines without it" do
      stats = Agentic::GenerationStats.new(id: "gen-1", prompt_tokens: 10, completion_tokens: 5, total_tokens: 15)
      allow(agent).to receive(:last_stats).and_return(stats)
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      orchestrator.add_task(Agentic::Task.new(description: "Unnamed", agent_spec: {"instructions" => "test"}, input: {}))

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line.keys).not_to include("model")
      expect(described_class.replay(path: path).models).to be_empty
    end

    it "omits token fields when the result carries no stats" do
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      orchestrator.add_task(Agentic::Task.new(description: "Free", agent_spec: {"instructions" => "test"}, input: {}))

      orchestrator.execute_plan(provider)

      line = File.readlines(path).map { |l| JSON.parse(l) }.find { |e| e["event"] == "task_succeeded" }
      expect(line.keys).not_to include("total_tokens")
      state = described_class.replay(path: path)
      expect(state.tokens).to be_empty
      expect(state.total_tokens).to be_nil
    end

    it "chains through existing hooks instead of replacing them" do
      observed = []
      hooks = journal.lifecycle_hooks(
        after_task_success: ->(task_id:, task:, result:, duration:) { observed << task_id }
      )
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: hooks)
      task = Agentic::Task.new(description: "Chained", agent_spec: {"instructions" => "test"}, input: {})
      orchestrator.add_task(task)

      orchestrator.execute_plan(provider)

      expect(observed).to eq([task.id])
    end
  end

  describe ".replay" do
    it "returns empty state for a journal that does not exist yet" do
      state = described_class.replay(path: File.join(dir, "missing.jsonl"))

      expect(state.completed_task_ids).to be_empty
      expect(state.status).to be_nil
    end

    it "reconstructs completed work and its outputs" do
      journal.record(:task_started, task_id: "t-1")
      journal.record(:task_succeeded, task_id: "t-1", output: {"answer" => 42})
      journal.record(:task_started, task_id: "t-2")
      journal.record(:task_failed, task_id: "t-2", error: "boom", error_type: "StandardError")
      journal.record(:plan_completed, plan_id: "p-1", status: "partial")

      state = described_class.replay(path: path)

      expect(state.plan_id).to eq("p-1")
      expect(state.status).to eq(:partial)
      expect(state.completed?("t-1")).to be true
      expect(state.outputs["t-1"]).to eq(answer: 42)
      expect(state.failed_task_ids).to eq(["t-2"])
      expect(state.failures["t-2"][:message]).to eq("boom")
    end

    it "treats a retry success after failure as completed" do
      journal.record(:task_failed, task_id: "t-1", error: "flaky", error_type: "TimeoutError")
      journal.record(:task_succeeded, task_id: "t-1", output: {"ok" => true})

      state = described_class.replay(path: path)

      expect(state.completed?("t-1")).to be true
      expect(state.failed_task_ids).to be_empty
      expect(state.failures).to be_empty
    end

    it "answers completed? by description, the cross-run idempotency key" do
      journal.record(:task_succeeded, task_id: "run1-uuid", description: "invoice-3", output: nil)

      state = described_class.replay(path: path)

      expect(state.completed?("invoice-3")).to be true
      expect(state.completed_descriptions).to eq(["invoice-3"])
    end
  end

  describe "descriptions on lifecycle events" do
    let(:agent) { double("Agent", execute: {"ok" => true}) }
    let(:provider) { double("AgentProvider", get_agent_for_task: agent) }

    it "records the task description on success events so reruns can resume by name" do
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      task = Agentic::Task.new(description: "monthly-report", agent_spec: {"instructions" => "x"}, input: {})
      orchestrator.add_task(task)
      orchestrator.execute_plan(provider)

      state = described_class.replay(path: path)

      expect(state.completed?("monthly-report")).to be true
    end
  end

  describe "replay totals with spend before a tool-level pause" do
    def write_lines(*entries)
      File.write(path, entries.map { |e| JSON.generate(e) + "\n" }.join)
    end

    let(:pause) do
      {"event" => "task_awaiting_human", "task_id" => "run1-task", "description" => "Gated",
       "error_type" => "ToolInputRequiredError", "message" => "needs approval",
       "prompt_tokens" => 151, "completion_tokens" => 16, "total_tokens" => 167,
       "cost" => 0.00003, "cost_complete" => true}
    end

    it "adds a resumed task's pause spend to its post-resume spend" do
      write_lines(pause,
        {"event" => "task_succeeded", "task_id" => "run2-task", "description" => "Gated", "output" => {},
         "prompt_tokens" => 200, "completion_tokens" => 20, "total_tokens" => 220,
         "cost" => 0.00004, "cost_complete" => true})

      state = described_class.replay(path: path)
      expect(state.pause_spend.length).to eq(1)
      expect(state.total_tokens).to eq(387)
      expect(state.total_cost).to be_within(1e-12).of(0.00007)
      expect(state.total_cost_complete?).to be(true)
    end

    it "counts a never-resumed pause, so a stalled task is not free" do
      write_lines(pause)

      state = described_class.replay(path: path)
      expect(state.awaiting_human?("run1-task")).to be(true)
      expect(state.total_tokens).to eq(167)
      expect(state.total_cost).to eq(0.00003)
      expect(state.total_cost_complete?).to be(true)
    end

    it "treats an unpriced pause as a lower bound, not zero" do
      write_lines(pause.except("cost", "cost_complete"),
        {"event" => "task_succeeded", "task_id" => "run2-task", "description" => "Gated", "output" => {},
         "total_tokens" => 10, "cost" => 0.00001, "cost_complete" => true})

      state = described_class.replay(path: path)
      expect(state.total_tokens).to eq(177)
      expect(state.total_cost).to eq(0.00001)
      expect(state.total_cost_complete?).to be(false)
    end

    it "leaves totals unknown for a pause line with no usage" do
      write_lines(pause.except("prompt_tokens", "completion_tokens", "total_tokens", "cost", "cost_complete"))

      state = described_class.replay(path: path)
      expect(state.pause_spend).to be_empty
      expect(state.total_tokens).to be_nil
      expect(state.total_cost).to be_nil
      expect(state.total_cost_complete?).to be(false)
    end
  end
end
