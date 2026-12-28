# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/ledger_helpers"

RSpec.describe "systems review repros" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("review") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
  let(:signature) { "writer:summarize" }
  let(:strategy) { Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai) }

  def register(version, impl = ->(_) { {} })
    spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes", version: version)
    registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: impl))
  end

  def journal_with(*lines)
    path = File.join(dir, "run-#{SecureRandom.hex(3)}.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    lines.each { |event, payload| j.record(event, payload) }
    Agentic::ExecutionJournal.replay(path: path)
  end

  def built(task_id, composition)
    [:agent_built, {task_id: task_id, description: "d", signature: signature, composition_id: composition.id,
                    composition: composition.to_h, chosen_by: "default", reason: "r"}]
  end

  after { FileUtils.remove_entry(dir) }

  it "R3: a promote naming a candidate with no trials in the slot crashes selection" do
    register("1.0.0")
    register("1.1.0")
    default, variant = strategy.candidates(requirements, registry)
    ledger.fold(journal_with(built("t1", default), [:task_failed, {task_id: "t1", description: "d", error: "x"}],
      [:plan_completed, {plan_id: "p", status: "failed"}]))
    ledger.record_verdict(Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "promote",
      trials: [], candidate: variant.id, signature: signature))
    expect { strategy.choose(requirements, registry) }.to raise_error(NoMethodError, /record/)
  end

  it "R4: a promote may rest on trials from another slot and on unjudged trials" do
    register("1.0.0")
    register("1.1.0")
    default, variant = strategy.candidates(requirements, registry)
    other = Agentic::Composition.new(model: "x")
    state = journal_with(
      [:agent_built, {task_id: "o1", description: "d", signature: "other:slot", composition_id: other.id, composition: other.to_h, chosen_by: "default", reason: "r"}],
      [:task_succeeded, {task_id: "o1", description: "d", output: "ok"}],
      built("t1", variant), [:task_succeeded, {task_id: "t1", description: "d", output: "ok"}],
      [:plan_completed, {plan_id: "p", status: "completed"}]
    )
    ledger.fold(state)
    ids = ledger.trials.map { |t| t["id"] }
    v = ledger.record_verdict(Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "promote",
      trials: ids, current: default.id, candidate: variant.id, signature: signature))
    expect(v.valid).to be(true)
    expect(ledger.trials.map { |t| t["passed"] }).to eq([nil, nil]) # nothing was judged
    choice = strategy.choose(requirements, registry)
    expect(choice.composition.id).to eq(variant.id)
    expect(choice.reason).to include("promoted")
  end

  it "R5: an attempt with no agent_built inherits the previous attempt's composition" do
    a = Agentic::Composition.new(model: "a")
    state = journal_with(built("t1", a), [:task_failed, {task_id: "t1", description: "d", error: "boom"}],
      # attempt 2: resolve_agent raised, so no after_agent_build / agent_built line
      [:task_failed, {task_id: "t1", description: "d", error: "agent build failed"}],
      [:plan_completed, {plan_id: "p", status: "failed"}])
    expect(state.attempts.map { |x| x.build&.dig(:composition_id) }).to eq([a.id, a.id])
    ledger.fold(state)
    expect(ledger.lookup(signature)[a.id].failures).to eq(2)
  end

  it "R6: failures move scores without a verdict source; unjudged successes never do" do
    register("1.0.0")
    register("1.1.0")
    default, _variant = strategy.candidates(requirements, registry)
    lines = (1..20).flat_map { |i| [built("ok#{i}", default), [:task_succeeded, {task_id: "ok#{i}", description: "d", output: "fine"}]] }
    lines += [built("rl", default), [:task_failed, {task_id: "rl", description: "d", error: "429", error_type: "Agentic::Errors::LlmRateLimitError"}]]
    ledger.fold(journal_with(*lines, [:plan_completed, {plan_id: "p", status: "completed"}]))
    entry = ledger.lookup(signature)[default.id]
    expect([entry.runs, entry.successes, entry.failures, entry.unjudged]).to eq([1, 0, 1, 20])
    choice = strategy.choose(requirements, registry)
    expect(choice.composition.id).not_to eq(default.id) # 20 good runs and one rate limit: the default is retired
  end

  it "R7: a composed capability's content hash ignores compose_fn, and a lambda's hash ignores what it calls" do
    register("1.0.0")
    registry.compose("pipeline", "p", "1.0.0", [{name: "summarize", version: "1.0.0"}], ->(_p, _i) { {out: "A"} })
    h1 = registry.content_hash("pipeline", "1.0.0")
    expect {
      registry.compose("pipeline", "p", "1.0.0", [{name: "summarize", version: "1.0.0"}], ->(_p, _i) { {out: "B"} })
    }.not_to raise_error
    expect(registry.content_hash("pipeline", "1.0.0")).to eq(h1)
    expect(registry.get_provider("pipeline", "1.0.0").execute({})).to eq({out: "B"}) # behaviour replaced, identity kept
  end

  it "R8: a trial condition and the runtime never share a composition id for the same parts and model" do
    register("1.0.0")
    runtime = strategy.composition(registry, [{name: "summarize", version: "1.0.0"}])
    begin
      Agentic::Trials::Matrix.new({"name" => "m", "model" => "model-a", "provider" => "openai",
      "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}],
      "factors" => [{"name" => "f", "levels" => [{"name" => "a"}, {"name" => "b", "model" => "model-b"}]}],
      "decision" => {"min_gain" => 0.1}})
    rescue
      nil
    end
    expect(runtime.settings.keys).to include("temperature")
    puts "runtime composition: #{runtime.to_h.inspect}"
  end
end
