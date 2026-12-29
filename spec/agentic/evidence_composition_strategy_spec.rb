# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

RSpec.describe Agentic::EvidenceCompositionStrategy do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("agentic_strategy") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
  let(:signature) { "writer:summarize" }
  let(:candidate_models) { [] }
  let(:strategy) do
    described_class.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai, candidate_models: candidate_models)
  end

  def register(version)
    spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes", version: version)
    registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
  end

  # Folds one plan in which each [composition, outcome] ran once; a judge
  # passed each success and failed each failure
  def evidence(*runs, into: ledger)
    path = File.join(dir, "run-#{SecureRandom.hex(3)}.jsonl")
    journal = Agentic::ExecutionJournal.new(path: path)
    passed = {}
    runs.each do |composition, outcome|
      task_id = SecureRandom.uuid
      journal.record(:agent_built, task_id: task_id, description: "d", signature: signature,
        composition_id: composition.id, composition: composition.to_h, chosen_by: "default", reason: "r")
      journal.record(:task_succeeded, task_id: task_id, description: "d", output: "ok")
      passed[task_id] = outcome == :success
    end
    journal.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    into.fold(Agentic::ExecutionJournal.replay(path: path), evaluation: evaluation(passed))
  end

  before do
    registry.clear
    register("1.0.0")
  end

  after do
    registry.clear
    FileUtils.remove_entry(dir)
  end

  describe "#candidates" do
    it "lists the default, then same-major versions newest first, then candidate models" do
      register("1.2.0")
      register("1.1.0")
      register("2.0.0")
      strategy = described_class.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai,
        candidate_models: ["model-b", {model: "model-c", provider: "anthropic"}, "model-a"])

      described = strategy.candidates(requirements, registry).map do |c|
        [c.capabilities.first[:version], c.model, c.provider]
      end

      # The default strategy picks the latest version (2.0.0); its same major has no other
      expect(described).to eq([
        ["2.0.0", "model-a", "openai"],
        ["2.0.0", "model-b", nil],
        ["2.0.0", "model-c", "anthropic"]
      ])
    end

    it "offers the other versions within the chosen major" do
      register("1.1.0")
      pinned = {"summarize" => {importance: 1.0, version_constraint: "1.0.0"}}

      versions = strategy.candidates(pinned, registry).map { |c| c.capabilities.first[:version] }

      expect(versions).to eq(%w[1.0.0 1.1.0])
    end
  end

  describe "#choose" do
    let(:candidate_models) { ["model-b", "model-c"] }
    let(:a) { strategy.candidates(requirements, registry)[0] }
    let(:b) { strategy.candidates(requirements, registry)[1] }
    let(:c) { strategy.candidates(requirements, registry)[2] }

    it "takes the default, chosen_by default, without evidence" do
      choice = strategy.choose(requirements, registry)

      expect(choice).to have_attributes(composition: a, chosen_by: "default", signature: signature,
        reason: "no evidence for writer:summarize; default selection")
      expect(strategy.evidence?(requirements, registry)).to be false
    end

    it "keeps the default after it failed, and says what its record is" do
      evidence([a, :failure])

      choice = strategy.choose(requirements, registry)

      expect(choice).to have_attributes(composition: a, chosen_by: "default",
        reason: "running the default #{a.id} (0/1, scores 0.33)")
      expect(strategy.evidence?(requirements, registry)).to be true
    end

    it "picks the composition a verdict promoted, once a person approves it" do
      plan, = trial_run!(ledger, dir: dir, signature: signature, results: {a => [false] * 8, b => [true] * 8})
      verdict = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan)
      expect(strategy.choose(requirements, registry).reason).to start_with("#{b.id} recommended by verdict #{verdict.id}, not approved")

      approve!(ledger, signature: signature, candidate: b)
      expect(strategy.choose(requirements, registry)).to have_attributes(composition: b, chosen_by: "evidence",
        reason: "#{b.id} promoted by verdict #{verdict.id}: won 8/8")
    end

    it "never takes a tally for a promotion" do
      evidence([a, :failure], [b, :success], [b, :success])

      expect(ledger.lookup(signature).promoted_id).to be_nil
      expect(strategy.choose(requirements, registry).reason).not_to include("promoted")
    end

    it "shows a better record without acting on it" do
      evidence([b, :success], [b, :success])

      choice = strategy.choose(requirements, registry)

      expect(choice.composition).to eq(a)
      expect(choice.reason).to eq("#{b.id} scores 0.75 (2/2); running the default #{a.id}")
    end

    it "doesn't run an approved composition that isn't a candidate any more, or was proved elsewhere" do
      plan, = trial_run!(ledger, dir: dir, signature: signature, results: {a => [false] * 8, b => [true] * 8})
      elsewhere = model_identity(b).transform_values { |identity| identity.merge("host" => "https://other.test") }
      promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, model: elsewhere)
      approve!(ledger, signature: signature, candidate: b)
      narrowed = described_class.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai)

      expect(strategy.choose(requirements, registry)).to have_attributes(composition: a, reason: include("proved on another model, host or version"))
      expect(narrowed.choose(requirements, registry)).to have_attributes(composition: a, reason: include("not a candidate for this run"))
    end

    it "is deterministic" do
      evidence([a, :failure])

      picks = Array.new(5) { strategy.choose(requirements, registry).composition.id }

      expect(picks.uniq).to eq([a.id])
    end

    it "chooses without evidence when the ledger is damaged" do
      File.write(ledger.path, "{nope")
      allow(Agentic.logger).to receive(:warn)

      expect(strategy.choose(requirements, registry).chosen_by).to eq("default")
      expect(Agentic.logger).to have_received(:warn).with(/choosing without evidence/)
    end

    it "keeps the pick as last_choice when used as a composition strategy" do
      capabilities = strategy.select_capabilities(requirements, registry)

      expect(capabilities).to eq([{name: "summarize", version: "1.0.0"}])
      expect(strategy.last_choice.composition).to eq(a)
    end
  end

  it "describes a stored agent's parts as chosen_by store" do
    agent = Agentic::Agent.build { |a| a.role = "Writer" }
    agent.add_capability("summarize", "1.0.0")

    choice = strategy.store_choice(agent, requirements)

    expect(choice).to have_attributes(chosen_by: "store", signature: signature)
    expect(choice.composition).to eq(strategy.composition(registry, [{name: "summarize", version: "1.0.0"}]))
    expect(choice.composition.capabilities.first).to include(sha256: registry.content_hash("summarize", "1.0.0"))
    expect(choice.reason).to include("stored agent \"Writer\" matched")
  end
end
