# frozen_string_literal: true

require "digest"
require "json"

module Agentic
  # Everything that affected a run (ADR-027 point 2): each part's name,
  # version, content hash and where it was placed; the instructions; the
  # settings; the model and provider requested; and the host the requests
  # go to. The model that actually answered is recorded on the trial, not
  # here.
  #
  # The runtime (AssemblingAgentProvider) and the trial runner build the
  # same identity for the same setup ({.instructions_digest}, {.host_for},
  # {.settings_of}), so a verdict on a trial condition names a composition
  # runtime selection can pick.
  #
  # A Composition is an immutable value. Parts are kept sorted, so the same
  # parts always give the same {#id}: the first 12 hex characters of the
  # SHA-256 of the canonical JSON of {#to_h}. Evidence is keyed by that id;
  # the signature ({.signature}) is only a label for the slot being filled
  # (ADR-027 point 3).
  #
  # Capabilities are the registry's parts ({name:, version:, sha256:,
  # mount:}); other parts (a trial's instruction fragments and content
  # blocks) are {kind:, id:, version:, sha256:, mount:}.
  #
  # @example
  #   composition = Agentic::Composition.new(
  #     capabilities: [{name: "web_search", version: "1.0.0", sha256: "ab12..."}],
  #     model: "gpt-4o-mini", provider: :openai,
  #     instructions: Agentic::Composition.digest("Answer briefly."),
  #     settings: {temperature: 0.0, max_tokens: 300}
  #   )
  #   composition.id # => "3f9a0c1d2e4b" (stable for these parts)
  #
  # @!attribute [r] capabilities
  #   @return [Array<Hash{Symbol=>String}>] {name:, version:, sha256:, mount:}, sorted by name
  # @!attribute [r] parts
  #   @return [Array<Hash{Symbol=>String}>] other parts, sorted by kind and id
  # @!attribute [r] model
  #   @return [String, nil] the model requested
  # @!attribute [r] provider
  #   @return [String, nil] the RubyLLM provider slug; nil lets RubyLLM resolve it
  # @!attribute [r] instructions
  #   @return [String, nil] SHA-256 of the instructions the model is given
  # @!attribute [r] settings
  #   @return [Hash{String=>Object}] max_tokens, temperature, protocol and
  #     provider options (reasoning settings among them), unset ones left out
  # @!attribute [r] host
  #   @return [String] the provider's API base the requests go to;
  #     {UNKNOWN_HOST} when it isn't known before the run (the provider
  #     can't be resolved, or isn't configured)
  Composition = Data.define(:capabilities, :parts, :model, :provider, :instructions, :settings, :host) do
    # Builds a canonical signature for a slot: the sorted requirement names
    # and the task's role (its agent_spec name), as
    # "role:requirement+requirement". The role is downcased, with runs of
    # whitespace turned into "_"; "agent" stands in for a missing role.
    #
    # @param requirement_names [Array<String, Symbol>] the task's requirement names
    # @param role [String, nil] the task's role (agent_spec name)
    # @return [String] e.g. "researcher:text_generation+web_search"
    def self.signature(requirement_names, role)
      role = role.to_s.strip.downcase.gsub(/\s+/, "_")
      role = "agent" if role.empty?
      names = Array(requirement_names).map(&:to_s).uniq.sort
      "#{role}:#{names.join("+")}"
    end

    # @param text [String, nil]
    # @return [String, nil] the SHA-256 of the text; nil for nil or empty text
    def self.digest(text)
      (text.nil? || text.to_s.empty?) ? nil : Digest::SHA256.hexdigest(text.to_s)
    end

    # The digest of what the model is told about the agent: the text
    # {Agent#build_system_message} puts before the capability list. The
    # runtime and the trial runner both use it, so the same agent gets the
    # same identity in either.
    # @param role [String, nil]
    # @param purpose [String, nil]
    # @param backstory [String, nil]
    # @param instructions [String, nil]
    # @return [String, nil] SHA-256, nil when there is no text
    def self.instructions_digest(role: nil, purpose: nil, backstory: nil, instructions: nil)
      digest(Agent.identity_text(role: role, purpose: purpose, backstory: backstory, instructions: instructions))
    end

    # The API base a provider's requests go to under a configuration, the
    # way RubyLlmChat resolves it: a custom base URL with no provider named
    # means OpenAI; otherwise a model with no provider named is looked up
    # in RubyLLM's model registry, as RubyLLM does
    # @param configuration [LegacyConfiguration]
    # @param provider [String, Symbol, nil]
    # @param model [String, nil] the model, to find its provider when none is named
    # @return [String] the host, or {UNKNOWN_HOST}
    def self.host_for(configuration, provider, model = nil)
      require "ruby_llm"
      slug = provider.to_s
      slug = "openai" if slug.empty? && configuration.api_base_url
      slug = registry_provider(model).to_s if slug.empty? && model
      klass = RubyLLM::Provider.providers[slug.to_sym] unless slug.empty?
      klass&.new(configuration.ruby_llm_context.config)&.api_base || self::UNKNOWN_HOST
    rescue RubyLLM::Error, RubyLLM::ConfigurationError, NotImplementedError, ArgumentError
      self::UNKNOWN_HOST
    end

    # @param model [String]
    # @return [String, nil] the provider RubyLLM's registry names for a model
    def self.registry_provider(model)
      RubyLLM.models.find(model.to_s).provider
    rescue
      nil
    end

    # The settings that can change a reply: what an LlmConfig sends, and
    # the tool round and call limits a configuration sets (a used-up round
    # limit fails the task, so the limit is part of the composition)
    # @param config [LlmConfig, nil]
    # @param configuration [LegacyConfiguration, nil] for tool_rounds and tool_calls
    # @param tools [Array<Class>] the RubyLLM tools every chat may call: what
    #   an agent can do is part of what was proved, so each one's name and
    #   code is included. A trial offers none of them
    # @return [Hash{String=>Object}]
    def self.settings_of(config, configuration = nil, tools: [])
      return {} unless config

      settings = {"max_tokens" => config.max_tokens, "temperature" => config.temperature,
                  "protocol" => config.protocol&.to_s, "provider_options" => config.provider_options}
      return settings unless configuration

      settings = settings.merge("tool_rounds" => configuration.tool_rounds, "tool_calls" => configuration.tool_calls)
      tools = Array(tools).map { |tool| [(tool.is_a?(Class) ? tool : tool.class).name.to_s, Digest::SHA256.hexdigest(JSON.generate(ContentIdentity.of(tool.is_a?(Class) ? tool : tool.class)))] }
      tools.empty? ? settings : settings.merge("tools" => tools.sort)
    end

    # A capability part as the registry holds it
    # @param registry [AgentCapabilityRegistry]
    # @param name [String]
    # @param version [String, nil]
    # @param mount [String] where it is placed
    # @return [Hash] {name:, version:, sha256:, mount:}; sha256 nil when not registered
    def self.capability_part(registry, name, version, mount: "capability")
      {name: name.to_s, version: version&.to_s, sha256: registry.content_hash(name.to_s, version&.to_s), mount: mount}
    end

    # Rebuilds a composition from {#to_h} output, with String or Symbol keys
    # (a journal replays with Symbol keys, a ledger file holds Strings).
    # @param hash [Hash]
    # @return [Composition]
    def self.from_h(hash)
      hash = hash.to_h.transform_keys(&:to_sym)
      new(capabilities: hash[:capabilities] || [], parts: hash[:parts] || [], model: hash[:model],
        provider: hash[:provider], instructions: hash[:instructions], settings: hash[:settings] || {}, host: hash[:host])
    end

    # @param capabilities [Array<Hash>] {name:, version:, sha256:, mount:} (String or Symbol keys)
    # @param parts [Array<Hash>] {kind:, id:, version:, sha256:, mount:}
    # @param model [String, nil] the model requested
    # @param provider [String, Symbol, nil] the provider slug
    # @param instructions [String, nil] SHA-256 of the instructions (see {.digest})
    # @param settings [Hash] see {.settings_of}
    # @param host [String, nil] see {.host_for}
    def initialize(capabilities: [], parts: [], model: nil, provider: nil, instructions: nil, settings: {}, host: nil)
      normalized = Array(capabilities).map do |capability|
        capability = capability.to_h.transform_keys(&:to_sym)
        {name: capability[:name].to_s, version: capability[:version]&.to_s, sha256: capability[:sha256]&.to_s,
         mount: (capability[:mount] || "capability").to_s}.freeze
      end
      sorted = normalized.uniq.sort_by { |c| [c[:name], c[:version].to_s, c[:mount]] }.freeze
      others = Array(parts).map do |part|
        part = part.to_h.transform_keys(&:to_sym)
        {kind: part[:kind].to_s, id: part[:id].to_s, version: part[:version]&.to_s, sha256: part[:sha256]&.to_s,
         mount: part[:mount]&.to_s}.freeze
      end.sort_by { |p| [p[:kind], p[:id], p[:mount].to_s] }.freeze

      super(
        capabilities: sorted,
        parts: others,
        model: model&.to_s,
        provider: (provider.nil? || provider.to_s.empty?) ? nil : provider.to_s,
        instructions: instructions&.to_s,
        settings: canonical(settings.to_h).reject { |_, v| v.nil? || v == {} }.freeze,
        host: (host.nil? || host.to_s.empty?) ? self.class::UNKNOWN_HOST : host.to_s
      )
    end

    # @return [String] first 12 hex characters of the SHA-256 of {#to_h} as JSON
    def id
      Digest::SHA256.hexdigest(JSON.generate(to_h))[0, 12]
    end

    # A copy with another model, provider and host; everything else kept
    # @param model [String, nil]
    # @param provider [String, Symbol, nil]
    # @param host [String, nil] the provider's host ({.host_for})
    # @return [Composition]
    def with_model(model, provider, host: nil)
      self.class.new(**to_h, model: model, provider: provider, host: host)
    end

    # A copy with other instructions; everything else kept
    # @param digest [String, nil] see {.instructions_digest}
    # @return [Composition]
    def with_instructions(digest)
      self.class.new(**to_h, instructions: digest)
    end

    # A copy with other capabilities; everything else kept
    # @param capabilities [Array<Hash>]
    # @return [Composition]
    def with_capabilities(capabilities)
      self.class.new(**to_h, capabilities: capabilities)
    end

    # A copy with one capability at another version
    # @param name [String] the capability to change
    # @param version [String] its new version
    # @param sha256 [String, nil] the new version's content hash
    # @return [Composition]
    def with_capability_version(name, version, sha256: nil)
      with_capabilities(capabilities.map { |c| (c[:name] == name) ? c.merge(version: version, sha256: sha256) : c })
    end

    # @return [Hash] the canonical form
    def to_h
      {capabilities: capabilities.map(&:dup), parts: parts.map(&:dup), model: model, provider: provider,
       instructions: instructions, settings: settings.dup, host: host}
    end

    # @return [String] short human form, e.g. "web_search@1.0.0 on gpt-4o-mini"
    def to_s
      names = capabilities.map { |c| "#{c[:name]}@#{c[:version]}" } + parts.map { |p| "#{p[:id]}@#{p[:version]}" }
      names = ["no capabilities"] if names.empty?
      model ? "#{names.join(", ")} on #{model}" : names.join(", ")
    end

    private

    def canonical(value)
      case value
      when Hash then value.map { |k, v| [k.to_s, canonical(v)] }.sort_by(&:first).to_h
      when Array then value.map { |v| canonical(v) }
      when Symbol then value.to_s
      else value
      end
    end
  end

  # The host of a composition whose host can't be known before the run: a
  # value of its own, never a wildcard (a verdict proved on a known host
  # never applies to it, nor one proved here to a known host)
  Composition::UNKNOWN_HOST = "unknown"
end
