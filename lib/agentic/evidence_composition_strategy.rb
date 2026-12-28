# frozen_string_literal: true

module Agentic
  # Picks a composition for a task from the ledger's evidence (ADR-025
  # point 5). It wraps a default strategy and never draws at random, so the
  # same ledger and registry always give the same pick.
  #
  # Candidates, in default order:
  # 1. the default selection (the wrapped strategy's capabilities on the run's model)
  # 2. per chosen capability, each other same-major version in the registry
  #    (newest first), the rest of the default left as it is
  # 3. the default capabilities on each model in candidate_models (one
  #    naming the run's own model is the default already)
  #
  # The pick:
  # * no candidate has evidence for the signature: the default ("default")
  # * a promoted candidate: a person approved the verdict that is its
  #   latest valid, unexpired promote by a listed judge
  #   (CompositionLedger::Standing#promotion), decided on the model and host
  #   it runs on now: it ("evidence"). A verdict nobody approved only
  #   recommends (ADR-027 Phase 2): it is named in the reason and changes
  #   nothing
  # * otherwise the highest score, untried candidates scoring 0.5, ties
  #   going to default order ("evidence"). A candidate that has failed and
  #   scores below retire_below is never picked while another candidate is
  #   untried or better.
  #
  # Every pick is an {AssemblyChoice} with a one-line reason, kept as
  # {#last_choice} for the provider to attach to the agent.
  class EvidenceCompositionStrategy < AgentCompositionStrategy
    # Score below which a composition that has failed is retired: 0 of 1
    # (score 1/3) is retired, 1 of 2 (score 1/2) is not
    DEFAULT_RETIRE_BELOW = 0.34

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
    # @param retire_below [Float] see {DEFAULT_RETIRE_BELOW}
    # @param instructions [String, nil] SHA-256 of the agent's instructions,
    #   part of every candidate's identity (ADR-027 point 2)
    # @param settings [Hash] the run's settings ({Composition.settings_of})
    # @param configuration [LegacyConfiguration] where each provider's host
    #   is read from ({Composition.host_for})
    def initialize(ledger:, role:, model: nil, provider: nil, candidate_models: [],
      default: DefaultCompositionStrategy.new, retire_below: DEFAULT_RETIRE_BELOW, instructions: nil, settings: {},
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
      @retire_below = retire_below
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

    # Whether the ledger holds a record for any candidate. When it does,
    # evidence decides and a stored agent is not reused.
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

      if standing.nil? || candidates.none? { |candidate| standing[candidate.id] }
        return choice(candidates.first, signature, "default", "no evidence for #{signature}; default selection")
      end

      held, open = candidates.partition { |candidate| standing[candidate.id]&.breaker }
      held_back = held.map { |candidate| {"composition_id" => candidate.id}.merge(standing[candidate.id].breaker) }
      if open.empty?
        reason = "every candidate's health breaker is open (#{breaker_notes(held_back)}); default selection"
        return choice(candidates.first, signature, "default", reason, held_back)
      end

      verdict = standing.promotion
      promoted = verdict && open.find { |candidate| candidate.id == verdict.candidate }
      if promoted && proved_on?(verdict, promoted, standing[promoted.id])
        return choice(promoted, signature, "evidence", promoted_reason(promoted, standing, verdict), held_back)
      end

      notes = [unapproved_note(standing), (breaker_notes(held_back) unless held_back.empty?)].compact
      pick_by_score(open, standing, signature, notes.empty? ? nil : notes.join("; "), held_back)
    end

    # @return [String] e.g. "ab12 held back: 3 LlmServerError in a row"
    def breaker_notes(held_back)
      held_back.map { |h| "#{h["composition_id"]} held back: #{h["count"]} #{h["error_type"].to_s.split("::").last} in a row" }.join("; ")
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

    def choice(composition, signature, chosen_by, reason, held_back = [])
      AssemblyChoice.new(composition: composition, signature: signature, chosen_by: chosen_by, reason: reason, held_back: held_back)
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

    # Says when a verdict recommends a composition no one approved: it
    # changes nothing until a person does (ADR-027 Phase 2)
    def unapproved_note(standing)
      verdict = standing.recommendation
      return nil if verdict.nil? || standing.approval_of(verdict)

      "#{verdict.candidate} recommended by verdict #{verdict.id}, not approved (agentic ledger approve)"
    end

    def pick_by_score(candidates, standing, signature, note = nil, held_back = [])
      scored = candidates.each_with_index.map do |candidate, index|
        entry = standing[candidate.id]
        {composition: candidate, entry: entry, score: entry ? entry.score : CompositionLedger::UNTRIED_SCORE, index: index}
      end
      retired, live = scored.partition { |c| c[:entry]&.failures&.positive? && c[:score] < @retire_below }
      pool = live.empty? ? retired : live
      best = pool.max_by { |c| [c[:score], -c[:index]] }

      reason = [note, reason_for(best, scored, retired, live.empty?)].compact.join("; ")
      choice(best[:composition], signature, "evidence", reason, held_back)
    end

    def reason_for(best, scored, retired, all_retired)
      notes = scored.filter_map do |c|
        next if c.equal?(best) || c[:entry].nil?

        retired.include?(c) ? "#{c[:composition].id} lost #{c[:entry].record}" : "#{c[:composition].id} scores #{format("%.2f", c[:score])} (#{c[:entry].record})"
      end
      notes.unshift("every candidate lost") if all_retired
      pick = if best[:entry]
        "picking #{best[:composition].id} (#{best[:entry].record}, scores #{format("%.2f", best[:score])})"
      else
        "trying #{best[:composition].id} (untried)"
      end
      [*notes, pick].join("; ")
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
