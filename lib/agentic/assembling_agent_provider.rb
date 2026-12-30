# frozen_string_literal: true

module Agentic
  # The default agent provider from 0.5 on (ADR-025 point 2): assembles each
  # task's agent from the capability registry. EvidenceCompositionStrategy
  # chooses the composition (capabilities, model, provider): the one a
  # person approved, else the default (ADR-027).
  #
  # Like DefaultAgentProvider, the agent takes its name, role, purpose and
  # instructions from the task's agent_spec, and gets an LLM client; the
  # client uses the chosen composition's model and provider.
  #
  # With store: true, a stored agent that matches the task
  # (PersistentAgentStore) is reused, recorded as chosen_by "store", when it
  # has the parts the strategy would pick. One with other parts is not: the
  # store is no way around a person's approval. The store isn't consulted
  # once the ledger has evidence for the task's signature.
  #
  # @example
  #   provider = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "gpt-4o-mini"))
  #   orchestrator.execute_plan(provider)
  class AssemblingAgentProvider
    # @return [CompositionLedger, nil] where evidence is read from
    attr_reader :ledger

    # @param llm_config [LlmConfig, nil] the run's model and settings
    # @param ledger [CompositionLedger, nil] the evidence; nil chooses without
    # @param store [Boolean] whether to reuse and keep agents in the agent
    #   store. Off by default: the ledger is what keeps what worked
    #   (ADR-025), and storing every run mints a new agent version each time
    # @param candidate_models [Array<Hash, String>] models that evidence is
    #   shown for and a person can approve, besides the run's (defaults to LegacyConfiguration#candidate_models)
    def initialize(llm_config = nil, ledger: CompositionLedger.resolve, store: false,
      candidate_models: Agentic.configuration.candidate_models)
      @llm_config = llm_config || LlmConfig.new
      @ledger = ledger
      @store = store
      @candidate_models = candidate_models
    end

    # Assembles the agent for a task
    # @param task [Task] the task that needs an agent
    # @return [Agent] the agent, with {Agent#assembly} set
    def get_agent_for_task(task)
      Agentic.initialize_agent_assembly
      engine = Agentic.agent_assembly_engine
      strategy = strategy_for(task)

      requirements = engine.analyze_requirements(task)
      use_store = @store && !strategy.evidence?(requirements, engine.registry)
      agent = engine.assemble_agent(task, strategy: strategy, store: use_store)
      identify(agent, task.agent_spec)
      choice = strategy.last_choice
      unless choice # the store supplied the agent
        choice = attached(strategy.store_choice(agent, requirements, engine.registry), agent, strategy, engine.registry)
        unless choice.composition.id == strategy.choose(requirements, engine.registry).composition.id
          agent = identify(engine.assemble_agent(task, strategy: strategy, store: false), task.agent_spec)
          choice = strategy.last_choice
        end
      end

      choice = attached(choice, agent, strategy, engine.registry)
      if choice.mismatch?
        Agentic.logger.warn("Assembled #{choice.composition} instead of the chosen #{choice.requested}: a part failed to attach")
      end
      agent.llm_client = LlmClient.new(@llm_config.merge(model: choice.composition.model, provider: choice.composition.provider))
      agent.assembly = choice
      agent
    end

    private

    def strategy_for(task)
      spec = task.agent_spec
      # What the agent is told about itself, as configure sets it, digested
      # the way the trial runner digests a condition's (M9)
      instructions = spec && Composition.instructions_digest(role: spec.name, purpose: spec.description, instructions: spec.instructions)
      EvidenceCompositionStrategy.new(
        ledger: @ledger, role: spec&.name,
        model: @llm_config.model, provider: @llm_config.provider,
        candidate_models: @candidate_models,
        instructions: instructions, settings: Composition.settings_of(@llm_config, Agentic.configuration, tools: Agentic.configuration.tools)
      )
    end

    # The choice as it attached: a requested part that didn't attach is
    # recorded as absent, and flagged (ADR-027 point 9). The instructions are
    # digested from the agent itself, so what it is told and what its
    # identity says can't differ
    def attached(choice, agent, strategy, registry)
      parts = agent.capabilities.map { |name, info| {name: name, version: info[:specification]&.version} }
      told = Composition.instructions_digest(role: agent.role, purpose: agent.purpose, backstory: agent.backstory, instructions: agent.instructions)
      composition = strategy.composition(registry, parts)
        .with_model(choice.composition.model, choice.composition.provider, host: choice.composition.host)
      choice.attached(composition.with_instructions(told))
    end

    # The agent_spec's identity, as DefaultAgentProvider sets it
    # @return [Agent]
    def identify(agent, spec)
      return agent unless spec

      agent.name = spec.name if spec.name
      agent.role = spec.name if spec.name
      agent.purpose = spec.description if spec.description
      agent.instructions = spec.instructions if spec.instructions
      agent
    end
  end
end
