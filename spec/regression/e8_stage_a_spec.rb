# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# E8 stage A (#170): a no-model probe of ten suspected record faults on
# main at 1bdfbee, made a regression spec by ADR-027 Phase 1 (point 9).
# Nine exposed a fault; the case numbers are the probe's. Each example
# failed on the old records and passes on the new ones. Histories are
# hand-written journals, so these show how agentic handles a fault, not how
# often one happens.
RSpec.describe "E8 stage A: record faults (ADR-027 Phase 1)" do
  include LedgerHelpers
  include TrialsHelpers

  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:signature) { "slot" }
  let(:a) { Agentic::Composition.new(capabilities: [{name: "writer", version: "1.0.0"}], model: "model-a", provider: "stub") }
  let(:b) { a.with_model("model-b", "stub") }

  around do |example|
    Dir.mktmpdir("agentic_e8") do |dir|
      @dir = dir
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  def ledger(name = "ledger")
    Agentic::CompositionLedger.new(path: File.join(@dir, "#{name}.json"))
  end

  def path(name)
    File.join(@dir, "#{name}.jsonl")
  end

  def replay(name)
    Agentic::ExecutionJournal.replay(path: path(name))
  end

  # One plan with one task; each attempt is [composition, :ok or :fail].
  # A :fail is the composition's own error (an invalid request): an outage
  # or an error of unknown cause would move no score (Outcome).
  def plan(name, plan_id, attempts, task_id: "t-#{plan_id}")
    journal = Agentic::ExecutionJournal.new(path: path(name))
    attempts.each do |composition, outcome|
      journal.record(:agent_built, task_id: task_id, composition_id: composition.id, composition: composition.to_h,
        signature: signature, chosen_by: "default", reason: "probe")
      if outcome == :ok
        journal.record(:task_succeeded, task_id: task_id, description: "d", output: "x", duration: 1, cost: 0.01)
      else
        journal.record(:task_failed, task_id: task_id, description: "d", error: "no", error_type: "Agentic::Errors::LlmInvalidRequestError", cost: 0.01)
      end
    end
    journal.record(:plan_completed, plan_id: plan_id, status: "completed")
    task_id
  end

  def tally(led, composition)
    entry = led.lookup(signature)&.[](composition.id)
    entry ? "#{entry.successes} of #{entry.runs}" : "no record"
  end

  describe "case 1: a part replaced under the same name and version" do
    around do |example|
      registry.clear
      example.run
    ensure
      registry.clear
    end

    def register(text)
      spec = Agentic::CapabilitySpecification.new(name: "probe_part", description: text, version: "1.0.0")
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {out: text} }))
    end

    it "is refused, and the identity it would have changed stays the first part's" do
      register("first")

      expect { register("second") }.to raise_error(Agentic::Errors::CapabilityConflictError)
      expect(registry.get("probe_part", "1.0.0").description).to eq("first")
      expect(registry.content_hash("probe_part", "1.0.0")).to eq(Agentic::AgentCapabilityRegistry.content_hash(
        registry.get("probe_part", "1.0.0"), registry.get_provider("probe_part", "1.0.0")
      ))
    end
  end

  describe "case 2: a part that fails to attach" do
    around do |example|
      ivars = %i[@agent_capability_registry @agent_store @agent_assembly_engine]
      saved = ivars.to_h { |ivar| [ivar, Agentic.instance_variable_get(ivar)] }
      ivars.each { |ivar| Agentic.instance_variable_set(ivar, nil) }
      registry.clear
      example.run
    ensure
      registry.clear
      saved.each { |ivar, value| Agentic.instance_variable_set(ivar, value) }
    end

    it "is recorded as absent, with what was requested beside it" do
      allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(@dir, "agents"))
      allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
      allow(Agentic.logger).to receive(:warn)
      ghost = Class.new(Agentic::AgentCompositionStrategy) { def select_capabilities(*) = [{name: "ghost", version: "1.0.0"}] }
      allow(Agentic::DefaultCompositionStrategy).to receive(:new).and_return(ghost.new)
      task = Agentic::Task.new(description: "d", agent_spec: Agentic::AgentSpecification.new(name: "r", description: "d", instructions: "i"))

      agent = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "m"), ledger: nil).get_agent_for_task(task)
      recorded = agent.assembly.composition.capabilities.map { |c| c[:name] }

      expect(recorded).to eq(agent.capabilities.keys)
      expect(recorded).to be_empty
      expect(agent.assembly.to_journal).to include(parts_mismatch: true,
        requested: include(capabilities: [include(name: "ghost")]))
    end
  end

  it "case 3: A fails, then B succeeds on a retry: A keeps its failure (A 0 of 1, B 1 of 1)" do
    task_id = plan("retry", "p", [[a, :fail], [b, :ok]])
    led = ledger
    led.fold(replay("retry"), evaluation: evaluation(task_id => true))

    expect([tally(led, a), tally(led, b)]).to eq(["0 of 1", "1 of 1"])
  end

  it "case 4: an evaluation that says 'failed' after the run was folded re-scores it (0 of 1)" do
    task_id = plan("late", "p", [[a, :ok]])
    led = ledger
    led.fold(replay("late"))
    led.fold(replay("late"), evaluation: evaluation(task_id => false))

    expect(tally(led, a)).to eq("0 of 1")
  end

  it "case 5: a run no evaluation ever reaches counts for nothing and is not promoted" do
    plan("none", "p", [[a, :ok]])
    led = ledger
    led.fold(replay("none"))

    expect(tally(led, a)).to eq("0 of 0")
    expect(led.lookup(signature)[a.id].unjudged).to eq(1)
    expect(led.lookup(signature).promoted).to be_nil
  end

  it "case 7: eight straight losses are never promoted (handled before Phase 1; kept)" do
    led = ledger
    8.times do |i|
      task_id = plan("loss#{i}", "p#{i}", [[a, :ok]])
      led.fold(replay("loss#{i}"), evaluation: evaluation(task_id => false))
    end

    expect(tally(led, a)).to eq("0 of 8")
    expect(led.lookup(signature).promoted).to be_nil
  end

  describe "case 9: both versions pass everything" do
    it "decides 'cannot tell', not reject, on a zero-width interval" do
      expect(Agentic::Trials::Statistics.decide(0.0, 0.0, 1.0, 0.10, 0.05)).to eq("inconclusive")
    end

    it "flags the ceiling, marks the verdict invalid and reports it inconclusive" do
      stub_model { "4 and 9" } # passes both assertions every time
      verdict_matrix = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05})
      result = runner(matrix: verdict_matrix).run
      section = result.summary["sections"]["all"]

      expect(section["per_condition"].values.map { |c| c["bound"] }).to eq(%w[ceiling ceiling])
      expect(section["verdict"]).to include("valid" => false, "outcome" => "inconclusive")
      expect(section["verdict"]["invalid_reason"]).to include("ceiling")
      expect(result.verdict).to have_attributes(valid: false, outcome: "inconclusive")
    end
  end

  it "case 10: a success written twice is counted once and charged once (1 of 1, cost 0.01)" do
    task_id = plan("dup", "p", [[a, :ok]])
    lines = File.readlines(path("dup"))
    File.write(path("dup"), lines.flat_map { |l| l.include?("task_succeeded") ? [l, l] : [l] }.join)
    led = ledger
    led.fold(replay("dup"), evaluation: evaluation(task_id => true))

    expect(replay("dup").total_cost).to be_within(1e-9).of(0.01)
    expect(tally(led, a)).to eq("1 of 1")
    expect(led.lookup(signature)[a.id].cost).to be_within(1e-9).of(0.01)
  end

  it "case 11: two arms that differ only in instructions have different identities" do
    data = {"name" => "m", "base" => {"role" => "r", "instructions" => "x", "model" => "gpt-4o-mini", "provider" => "openai"},
            "factors" => [{"name" => "f", "levels" => [{"name" => "off"},
              {"name" => "on", "instructions" => [{"id" => "i", "version" => "1", "text" => "Be careful."}]}]}],
            "design" => {"type" => "verdict"}, "effect_of_interest" => 0.1, "baseline_pass_rate" => 0.5,
            "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "difference_sd" => 0.39}
    m = Agentic::Trials::Matrix.new(data)
    ids = Agentic::Trials::Design.conditions(m).map { |c| Agentic::Trials::Assembly.new(m, c).composition.id }

    expect(ids.uniq.size).to eq(2)
  end

  describe "case 13: two separate trial runs both start at t00001" do
    it "keeps both in one ledger when written by hand with the same plan and task ids" do
      led = ledger
      plan("runA", "t00001", [[a, :ok]])
      plan("runB", "t00001", [[a, :ok]])
      led.fold(replay("runA"), evaluation: evaluation("t-t00001" => true))
      led.fold(replay("runB"), evaluation: evaluation("t-t00001" => true))

      expect(tally(led, a)).to eq("2 of 2")
    end

    it "prefixes the runner's trial ids with the run id, so two runs fold side by side" do
      stub_model { "4" }
      led = ledger("shared")
      first = runner(ledger: led, fold: true, out: File.join(@dir, "one")).run
      second = runner(ledger: led, fold: true, out: File.join(@dir, "two")).run

      runs = led.signatures.sum { |s| led.lookup(s).entries.values.sum(&:runs) }

      expect(runs).to eq(first.records.size + second.records.size)
      expect(first.records.map { |r| r["trial_id"] }).to all(start_with("#{first.run_id}-t"))
      expect(first.run_id).not_to eq(second.run_id)
    end
  end
end
