# frozen_string_literal: true

module Agentic
  # Picks a composition for a task (ADR-025 point 5, as amended by ADR-027).
  # It wraps a default strategy and never draws at random, so the same
  # ledger and registry always give the same pick.
  #
  # Until ADR-027's E7 passes, only a person changes what runs. The pick is
  # one of two:
  # * the composition a person approved, while the approval is in force
  #   (CompositionLedger::Standing#promotion), it was proved on the model and
  #   host it would run on now ({#proved_on?}), and its health breaker is
  #   closed: chosen_by "evidence";
  # * otherwise the default selection: chosen_by "default".
  #
  # Scores, verdicts nobody approved and open breakers change nothing. They
  # are named in the choice's reason, as recommendations and alerts. An
  # approved composition the breaker holds back gives way to the default,
  # never to another candidate.
  #
  # Candidates, what evidence is shown for and what a person can approve:
  # 1. the default selection (the wrapped strategy's capabilities on the run's model)
  # 2. per chosen capability, each other same-major version in the registry
  #    (newest first), the rest of the default left as it is
  # 3. the default capabilities on each model in candidate_models (one
  #    naming the run's own model is the default already)
  #
  # A person can also approve a composition with other capabilities, on one
  # of those models, that a trial proved in this slot.
  #
  # Every pick is an {AssemblyChoice} with a one-line reason, kept as
  # {#last_choice} for the provider to attach to the agent.
  class EvidenceCompositionStrategy < AgentCompositionStrategy
    # @return [AssemblyChoice, nil] the pick made by the last
    #   {#select_capabilities} call; nil before one
    attr_reader :last_choice

    # @param ledger [CompositionLedger, nil] the evidence; nil means none
    # @param role [String, nil] the task's role (agent_spec name), part of the signature
    # @param model [String, nil] the run's model, for the default composition
    # @param provider [String, Symbol, nil] the run's provider
    # @param candidate_models [Array<Hash, String>] other models to try
    #   ({model:, provider:} hashes or model names)
    # @param default [AgentCompositionStrategy] picks the default capabilities
    # @param instructions [String, nil] SHA-256 of the agent's instructions,
    #   part of every candidate's identity (ADR-027 point 2)
    # @param settings [Hash] the run's settings ({Composition.settings_of})
    # @param configuration [LegacyConfiguration] where each provider's host
    #   is read from ({Composition.host_for})
    def initialize(ledger:, role:, model: nil, provider: nil, candidate_models: [],
      default: DefaultCompositionStrategy.new, instructions: nil, settings: {},
      configuration: Agentic.configuration)
      @instructions = instructions
      @settings = settings
      @configuration = configuration
      @hosts = {}
      @ledger = ledger
      @role = role
      @model = model
      @provider = provider
      @candidate_models = LegacyConfiguration.normalize_candidate_models(candidate_models)
      @default = default
      @last_choice = nil
    end

    # @param requirements [Hash{String=>Hash}] the task's requirements
    # @return [String] the slot the task fills
    def signature_for(requirements)
      Composition.signature(requirements.keys, @role)
    end

    # Selects capabilities by choosing a composition; the choice is kept as
    # {#last_choice}
    # @param requirements [Hash] the capability requirements
    # @param registry [AgentCapabilityRegistry] the capability registry
    # @return [Array<Hash>] {name:, version:} of the chosen composition
    def select_capabilities(requirements, registry)
      @last_choice = choose(requirements, registry)
      @last_choice.composition.capabilities.map { |c| c.slice(:name, :version) }
    end

    # Every composition that can fill the task's slot, in default order
    # @param requirements [Hash] the capability requirements
    # @param registry [AgentCapabilityRegistry] the capability registry
    # @return [Array<Composition>] the default first; no duplicates
    def candidates(requirements, registry)
      default = composition(registry, @default.select_capabilities(requirements, registry))

      variants = default.capabilities.flat_map do |capability|
        other_versions(registry, capability).map do |version|
          default.with_capability_version(capability[:name], version, sha256: registry.content_hash(capability[:name], version))
        end
      end
      models = @candidate_models.filter_map do |candidate|
        next if run_model?(candidate)

        default.with_model(candidate[:model], candidate[:provider], host: host_for(candidate[:provider], candidate[:model]))
      end

      [default, *variants, *models].uniq(&:id)
    end

    # Whether the ledger holds a record for any candidate. When it does, a
    # stored agent is not reused.
    # @param requirements [Hash] the capability requirements
    # @param registry [AgentCapabilityRegistry] the capability registry
    # @return [Boolean]
    def evidence?(requirements, registry)
      standing = standing_for(signature_for(requirements))
      !standing.nil? && candidates(requirements, registry).any? { |candidate| standing[candidate.id] }
    end

    # Picks a composition
    # @param requirements [Hash] the capability requirements
    # @param registry [AgentCapabilityRegistry] the capability registry
    # @return [AssemblyChoice]
    def choose(requirements, registry)
      signature = signature_for(requirements)
      candidates = candidates(requirements, registry)
      standing = standing_for(signature)

      if standing.nil?
        return choice(candidates.first, signature, "default", "no evidence for #{signature}; default selection")
      end

      verdict = standing.promotion
      approved = verdict && approved_candidate(verdict, standing, candidates, registry)
      open_breakers = [*candidates, approved].compact.uniq(&:id).filter_map do |candidate|
        breaker = standing[candidate.id]&.breaker
        {"composition_id" => candidate.id}.merge(breaker) if breaker
      end
      proved = approved && proved_on?(verdict, approved, standing[approved.id])
      if proved && open_breakers.none? { |b| b["composition_id"] == approved.id }
        return choice(approved, signature, "evidence", promoted_reason(approved, standing, verdict), open_breakers)
      end

      notes = [approval_note(verdict, approved, proved, open_breakers), unapproved_note(standing),
        *score_notes(candidates.drop(1), standing), default_note(candidates.first, standing, open_breakers)]
      choice(candidates.first, signature, "default", notes.compact.join("; "), open_breakers)
    end

    # Whether a verdict was decided on what this candidate runs on now
    # (ADR-027 point 5: a change needs a new verdict): the same requested
    # model, provider (when named) and host, an unknown host being a value
    # of its own; the same agentic and RubyLLM versions; and, when the
    # candidate's latest trial reported the model that answered, that
    # model. Gem versions are part of the candidate's capability content
    # hashes, so of its id.
    # @param verdict [Verdict]
    # @param candidate [Composition]
    # @param entry [CompositionLedger::Entry, nil] the candidate's evidence
    # @return [Boolean]
    def proved_on?(verdict, candidate, entry = nil)
      identity = verdict.model["candidate"]
      return false unless identity.is_a?(Hash) && identity["requested"].to_s == candidate.model.to_s
      return false if candidate.provider && identity["provider"].to_s != candidate.provider.to_s
      return false unless (identity["host"] || Composition::UNKNOWN_HOST).to_s == candidate.host.to_s
      return false unless identity["agentic"] == VERSION && identity["ruby_llm"] == RubyLLM::VERSION

      entry&.last_model.nil? || identity["reported"].to_s == entry.last_model.to_s
    end

    # The choice for an agent the store supplied (no evidence to say otherwise)
    # @param agent [Agent] the stored agent
    # @param requirements [Hash] the task's requirements
    # @param registry [AgentCapabilityRegistry] for the parts' content hashes
    # @return [AssemblyChoice]
    def store_choice(agent, requirements, registry = AgentCapabilityRegistry.instance)
      capabilities = agent.capabilities.map do |name, info|
        {name: name, version: info[:specification]&.version}
      end
      signature = signature_for(requirements)
      choice(composition(registry, capabilities), signature, "store", "stored agent #{agent.role.inspect} matched; no evidence for #{signature}")
    end

    # A composition of these capabilities with the run's model, instructions and settings
    # @param registry [AgentCapabilityRegistry]
    # @param capabilities [Array<Hash>] {name:, version:}
    # @return [Composition]
    def composition(registry, capabilities)
      parts = capabilities.map { |c| Composition.capability_part(registry, c[:name], c[:version]) }
      Composition.new(capabilities: parts, model: @model, provider: @provider, instructions: @instructions, settings: @settings,
        host: host_for(@provider, @model))
    end

    private

    def choice(composition, signature, chosen_by, reason, breaker_open = [])
      AssemblyChoice.new(composition: composition, signature: signature, chosen_by: chosen_by, reason: reason, breaker_open: breaker_open)
    end

    # A damaged ledger must not stop a run: warn, and choose without evidence
    def standing_for(signature)
      @ledger&.lookup(signature)
    rescue Errors::LedgerDamagedError => e
      Agentic.logger.warn("#{e.message}; choosing without evidence")
      nil
    end

    def promoted_reason(promoted, standing, verdict)
      entry = standing[promoted.id]
      record = entry ? "won #{entry.record}" : "no trials in this slot"
      "#{promoted.id} promoted by verdict #{verdict.id}: #{record}"
    end

    # A provider's host, read once per strategy
    def host_for(provider, model)
      key = [provider.to_s, model.to_s]
      @hosts[key] = Composition.host_for(@configuration, provider, model) unless @hosts.key?(key)
      @hosts[key]
    end

    # The composition a person approved, as this run would assemble it. It
    # may have other capabilities than any candidate (a trial can prove an
    # added or dropped part): then it is built from the parts it was proved
    # with, on a model this run may use. Its id says whether that is still
    # what was proved: a part whose content changed, other instructions or
    # settings, or a part assembly can't place give another id, and nil.
    def approved_candidate(verdict, standing, candidates, registry)
      listed = candidates.find { |candidate| candidate.id == verdict.candidate }
      return listed if listed

      proved = standing[verdict.candidate]&.composition
      base = proved && candidates.find { |c| [c.model, c.provider, c.host] == [proved.model, proved.provider, proved.host] }
      return nil unless base

      parts = proved.capabilities.map { |c| Composition.capability_part(registry, c[:name], c[:version], mount: c[:mount]) }
      rebuilt = base.with_capabilities(parts)
      rebuilt if rebuilt.id == verdict.candidate
    end

    # Why an approval in force isn't what runs
    def approval_note(verdict, approved, proved, open_breakers)
      return nil unless verdict
      return "#{verdict.candidate} approved but not a candidate for this run" unless approved
      return "#{approved.id} approved but proved on another model, host or version: it needs a new verdict" unless proved

      "#{approved.id} approved but held back: #{breaker_note(open_breakers.find { |b| b["composition_id"] == approved.id })}"
    end

    # A verdict that recommends a composition no one approved: it changes
    # nothing until a person does (ADR-027 Phase 2)
    def unapproved_note(standing)
      verdict = standing.recommendation
      return nil if verdict.nil? || standing.promotion&.candidate == verdict.candidate

      "#{verdict.candidate} recommended by verdict #{verdict.id}, not approved (agentic ledger approve)"
    end

    # The other candidates' scores: shown, never acted on
    def score_notes(others, standing)
      others.filter_map { |c| (entry = standing[c.id]) && "#{c.id} scores #{format("%.2f", entry.score)} (#{entry.record})" }
    end

    def default_note(default, standing, open_breakers)
      entry = standing[default.id]
      note = "running the default #{default.id}"
      note += " (#{entry.record}, scores #{format("%.2f", entry.score)})" if entry
      breaker = open_breakers.find { |b| b["composition_id"] == default.id }
      breaker ? "#{note}, which is failing: #{breaker_note(breaker)}" : note
    end

    # @return [String] e.g. "3 errors in a row (LlmServerError, LlmTimeoutError)"
    def breaker_note(breaker)
      "#{breaker["count"]} errors in a row (#{breaker["error_types"].map { |type| type.to_s.split("::").last }.join(", ")})"
    end

    # A candidate naming the run's own model (with no provider, or the
    # run's) is the default, not another hypothesis
    def run_model?(candidate)
      candidate[:model] == @model.to_s && (candidate[:provider].nil? || candidate[:provider] == @provider&.to_s)
    end

    # Other registered versions of a capability with the same major
    # version, newest first; none for versions that aren't Gem::Versions
    def other_versions(registry, capability)
      current = Gem::Version.new(capability[:version].to_s)
      versions = registry.list.dig(capability[:name], :versions) || []
      versions
        .select { |version| Gem::Version.correct?(version) }
        .map { |version| Gem::Version.new(version) }
        .select { |version| version.segments.first == current.segments.first && version != current }
        .sort.reverse.map(&:to_s)
    rescue ArgumentError
      []
    end
  end
end
