# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Agentic::AssemblingAgentProvider do
  let(:dir) { Dir.mktmpdir("agentic_provider") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:llm_config) { Agentic::LlmConfig.new(model: "model-a", provider: :openai, temperature: 0.2) }
  let(:spec) { Agentic::AgentSpecification.new(name: "Writer", description: "Writes summaries", instructions: "Be brief") }

  def task
    Agentic::Task.new(description: "Summarize the notes", agent_spec: spec, input: {}, capabilities: ["summarize"])
  end

  # Isolated assembly state: a fresh store under dir, and only our capability
  around do |example|
    ivars = %i[@agent_capability_registry @agent_store @agent_assembly_engine]
    saved = ivars.to_h { |ivar| [ivar, Agentic.instance_variable_get(ivar)] }
    ivars.each { |ivar| Agentic.instance_variable_set(ivar, nil) }
    registry.clear
    example.run
  ensure
    registry.clear
    saved.each { |ivar, value| Agentic.instance_variable_set(ivar, value) }
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    capability = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes text", version: "1.0.0")
    registry.register(capability, Agentic::CapabilityProvider.new(capability: capability, implementation: ->(_) { {} }))
  end

  def fold(agent, outcome)
    path = File.join(dir, "run-#{SecureRandom.hex(3)}.jsonl")
    journal = Agentic::ExecutionJournal.new(path: path)
    journal.record(:agent_built, task_id: "t", description: "d", **agent.assembly.to_journal)
    journal.record((outcome == :success) ? :task_succeeded : :task_failed, task_id: "t", description: "d", output: "x", error: "e",
      error_type: "Agentic::Errors::LlmInvalidRequestError")
    journal.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: path))
  end

  it "honors the agent_spec like DefaultAgentProvider, plus the capabilities" do
    agent = described_class.new(llm_config, ledger: ledger, store: false).get_agent_for_task(task)

    expect(agent).to have_attributes(name: "Writer", role: "Writer", purpose: "Writes summaries", instructions: "Be brief")
    expect(agent.capabilities.keys).to include("summarize")
    expect(agent.llm_client.config).to have_attributes(model: "model-a", provider: :openai, temperature: 0.2)
    expect(agent.model).to eq("model-a")
  end

  it "records a default choice the journal can write" do
    agent = described_class.new(llm_config, ledger: ledger, store: false).get_agent_for_task(task)

    expect(agent.assembly).to have_attributes(chosen_by: "default", signature: start_with("writer:"))
    expect(agent.assembly.composition.model).to eq("model-a")
    expect(agent.assembly.composition.capabilities).to include(a_hash_including(name: "summarize", version: "1.0.0",
      sha256: registry.content_hash("summarize", "1.0.0")))
    expect(agent.assembly.composition.instructions).to match(/\A\h{64}\z/)
    expect(agent.assembly.composition.settings).to include("temperature" => 0.2)
    expect(agent.assembly).not_to be_mismatch
  end

  # ADR-027 point 9: a part that fails to attach is recorded as absent
  it "records what attached, and what was requested, when a part fails to attach" do
    ghost = Class.new(Agentic::AgentCompositionStrategy) do
      def select_capabilities(*) = [{name: "summarize", version: "1.0.0"}, {name: "ghost", version: "1.0.0"}]
    end
    allow(Agentic::DefaultCompositionStrategy).to receive(:new).and_return(ghost.new)
    allow(Agentic.logger).to receive(:warn)

    agent = described_class.new(llm_config, ledger: ledger, store: false).get_agent_for_task(task)
    choice = agent.assembly

    expect(agent.capabilities.keys).to eq(["summarize"])
    expect(choice.composition.capabilities.map { |c| c[:name] }).to eq(["summarize"])
    expect(choice.requested.capabilities.map { |c| c[:name] }).to eq(%w[ghost summarize])
    expect(choice.to_journal).to include(parts_mismatch: true, requested_composition_id: choice.requested.id,
      composition_id: choice.composition.id)
    expect(Agentic.logger).to have_received(:warn).with(/failed to attach/)
  end

  it "configures the LLM client for the composition evidence picks" do
    provider = described_class.new(llm_config, ledger: ledger, store: false, candidate_models: ["model-b"])
    fold(provider.get_agent_for_task(task), :failure)

    agent = provider.get_agent_for_task(task)

    expect(agent.assembly).to have_attributes(chosen_by: "evidence", reason: end_with("(untried)"))
    expect(agent.llm_client.config).to have_attributes(model: "model-b", provider: nil, temperature: 0.2)
  end

  it "reads candidate models from the configuration by default" do
    allow(Agentic.configuration).to receive(:candidate_models).and_return([{model: "model-z", provider: "anthropic"}])
    provider = described_class.new(llm_config, ledger: ledger, store: false)
    fold(provider.get_agent_for_task(task), :failure)

    expect(provider.get_agent_for_task(task).llm_client.config).to have_attributes(model: "model-z", provider: :anthropic)
  end

  it "does not write to the agent store by default, so runs don't mint agent versions" do
    provider = described_class.new(llm_config, ledger: ledger)
    provider.get_agent_for_task(task)
    agent = provider.get_agent_for_task(task)

    stored = Dir.glob(File.join(Agentic.configuration.agent_store_path, "*", "*.json"))
    expect(stored).to be_empty
    expect(agent.assembly.chosen_by).not_to eq("store")
  end

  describe "with the agent store (store: true)" do
    it "reuses a stored agent as chosen_by store while the ledger has no evidence" do
      provider = described_class.new(llm_config, ledger: ledger, store: true)
      provider.get_agent_for_task(task) # assembles and stores

      agent = provider.get_agent_for_task(task)

      expect(agent.assembly).to have_attributes(chosen_by: "store", reason: include("stored agent"))
      expect(agent.assembly.composition.model).to eq("model-a")
      expect(agent).to have_attributes(role: "Writer", instructions: "Be brief")
    end

    it "lets evidence win over a store hit, without consulting the store" do
      provider = described_class.new(llm_config, ledger: ledger, store: true, candidate_models: ["model-b"])
      fold(provider.get_agent_for_task(task), :failure)
      allow(Agentic.agent_assembly_engine).to receive(:find_suitable_agent).and_call_original

      agent = provider.get_agent_for_task(task)

      expect(agent.assembly.chosen_by).to eq("evidence")
      expect(Agentic.agent_assembly_engine).not_to have_received(:find_suitable_agent)
    end
  end

  it "assembles without evidence when the ledger is off" do
    agent = described_class.new(llm_config, ledger: nil, store: false).get_agent_for_task(task)

    expect(agent.assembly.chosen_by).to eq("default")
  end
end
