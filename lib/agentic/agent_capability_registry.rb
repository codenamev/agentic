# frozen_string_literal: true

require "digest"
require "json"
require "singleton"

module Agentic
  # Central registry for agent capabilities
  # @attr_reader [Hash] capabilities The registered capabilities by name and version
  # @attr_reader [Hash] providers The registered capability providers by name and version
  class AgentCapabilityRegistry
    include Singleton

    # Specification attributes #find accepts as bare criteria keys, beyond the
    # named comparators (min_version, has_input, ...). Mirrors
    # CapabilitySpecification#to_h.
    QUERYABLE_ATTRIBUTES = %i[name description version inputs outputs dependencies].freeze

    # Shape a min_version/max_version criterion must have to be compared.
    VERSION_BOUND = /\A\d+(\.\d+)*\z/

    attr_reader :capabilities, :providers

    # The content hash of a capability (ADR-027 point 2): its
    # specification, its rules' code, and what its implementation is
    # ({ContentIdentity}: the bytes of your source files that define it and
    # its ancestors, the values of the plain-data constants they name, and
    # the name and version of any installed gem, agentic included, its code
    # lives in). The same on every Ruby from 3.3 to 4.1. For what it can't see
    # (values a closure captured, runtime state), see ContentIdentity.
    # @param capability [CapabilitySpecification]
    # @param provider [CapabilityProvider, nil]
    # @param composition [Hash, nil] for a composed capability: its
    #   compose_fn's identity and its dependencies' content hashes
    # @return [String] SHA-256 hex digest
    def self.content_hash(capability, provider, composition: nil)
      spec = JSON.parse(JSON.generate(capability.to_h))
      identity = {"spec" => spec, "rules" => ContentIdentity.plain(capability.rules),
                  "implementation" => composition || ContentIdentity.of(provider&.implementation)}
      Digest::SHA256.hexdigest(JSON.generate(identity))
    end

    def initialize
      @capabilities = {}
      @providers = {}
      @hashes = {}
      @standard = {}
      # The conflict check and the write it guards happen as one step
      @lock = Mutex.new
    end

    # @param name [String]
    # @param version [String]
    # @return [Boolean] whether the name and version hold a standard
    #   capability (a default your registration would replace)
    def standard?(name, version)
      @standard.dig(name, version) == true
    end

    # Register a capability with the registry. Registering the same content
    # again is a no-op; different content under a name and version already
    # registered is refused (ADR-027 point 7).
    #
    # The gem's standard capabilities (Capabilities.register_standard_capabilities)
    # are defaults, registered with standard: true. A default fills a free
    # name and version and never replaces anything. Your registration of a
    # name and version a default holds replaces the default, so the
    # README's examples (their own text_generation 1.0.0) work whether
    # they run before or after assembly starts. The replacement has its own
    # content hash, so it is a new composition identity and inherits none
    # of the default's evidence. Content you registered is never replaced.
    #
    # @param capability [CapabilitySpecification] The capability to register
    # @param provider [CapabilityProvider] The provider of the capability
    # @param standard [Boolean] true only for the gem's standard capabilities
    # @return [CapabilitySpecification] The registered capability (for a
    #   default that found the name and version taken, the one that holds it)
    # @raise [Errors::CapabilityConflictError] for different content under
    #   a name and version you already registered
    # @raise [ArgumentError] for an implementation that isn't a Proc or a
    #   Class: none other can run, or be told apart by its code
    def register(capability, provider, standard: false)
      validate_capability!(capability)
      validate_implementation!(capability, provider)
      hash = self.class.content_hash(capability, provider)
      captured = ContentIdentity.captured(provider&.implementation) unless standard
      if captured&.any?
        Agentic.logger.warn("#{capability.name} v#{capability.version} uses #{captured.join(", ")} from the code around its lambda. " \
          "The value isn't part of the capability's identity: when it changes, register a new version, or old evidence and approvals carry over")
      end
      @lock.synchronize { store(capability, provider, hash, standard: standard) }
    end

    # @param name [String]
    # @param version [String, nil] nil for the latest
    # @return [String, nil] the registered capability's content hash
    def content_hash(name, version = nil)
      version ||= get_latest_version(name)
      @hashes.dig(name, version)
    end

    # Get a capability by name and version
    # @param name [String] The name of the capability
    # @param version [String, nil] The version of the capability, or nil for latest
    # @return [CapabilitySpecification, nil] The capability or nil if not found
    def get(name, version = nil)
      return nil unless @capabilities[name]

      if version.nil?
        # Get the latest version
        version = get_latest_version(name)
        return nil unless version
      end

      @capabilities[name][version]
    end

    # Resolve a requested version to the newest registered version that is
    # semver-compatible with it (same major, minor >= requested). Used when a
    # stored reference points at a version that is no longer registered.
    # @param name [String] The name of the capability
    # @param version [String] The requested version
    # @return [String, nil] The compatible registered version, or nil if none
    def resolve_compatible_version(name, version)
      return version if get(name, version)
      return nil unless @capabilities[name] && version

      requested = CapabilitySpecification.new(name: name, description: "requested v#{version}", version: version)
      candidates = @capabilities[name].values.select { |candidate| candidate.compatible_with?(requested) }
      return nil if candidates.empty?

      # Reversed for the same tie-break as get_latest_version.
      candidates.map(&:version).reverse.max { |a, b| compare_versions(a, b) }
    end

    # Get the provider for a capability
    # @param name [String] The name of the capability
    # @param version [String, nil] The version of the capability, or nil for latest
    # @return [CapabilityProvider, nil] The provider or nil if not found
    def get_provider(name, version = nil)
      return nil unless @providers[name]

      if version.nil?
        # Get the latest version
        version = get_latest_version(name)
        return nil unless version
      end

      @providers[name][version]
    end

    # Find capabilities matching criteria
    # @param criteria [Hash] The search criteria
    # @return [Array<CapabilitySpecification>] Matching capabilities
    def find(criteria = {})
      # Filter capabilities based on criteria
      results = []

      @capabilities.each do |name, versions|
        versions.each do |version, capability|
          if matches_criteria?(capability, criteria)
            results << capability
          end
        end
      end

      results
    end

    # List all registered capabilities
    # @param include_providers [Boolean] Whether to include providers in the output
    # @return [Hash] Map of capability names to arrays of version strings
    def list(include_providers: false)
      result = {}

      @capabilities.each do |name, versions|
        result[name] = {
          versions: versions.keys,
          latest: get_latest_version(name)
        }

        if include_providers
          result[name][:providers] = {}
          versions.each do |version, _|
            result[name][:providers][version] = @providers[name][version] if @providers[name][version]
          end
        end
      end

      result
    end

    # Compose capabilities into a new capability
    #
    # The composition may declare its own inputs/outputs contract; when it
    # does, the composed capability is validated at its boundary exactly
    # like a primitive one.
    #
    # @param name [String] The name of the composed capability
    # @param description [String] Description of the composed capability
    # @param version [String] The version of the composed capability
    # @param capabilities [Array<Hash>] The capabilities to compose
    # @param compose_fn [Proc] The function to use for composition
    # @param inputs [Hash] Optional declared inputs for the composition as a whole
    # @param outputs [Hash] Optional declared outputs for the composition as a whole
    # @return [CapabilitySpecification] The composed capability
    def compose(name, description, version, capabilities, compose_fn, inputs: {}, outputs: {})
      # Get the individual capabilities
      capability_instances = []
      capability_providers = []

      capabilities.each do |cap_spec|
        cap_name = cap_spec[:name]
        cap_version = cap_spec[:version]

        capability = get(cap_name, cap_version)
        raise "Capability not found: #{cap_name} v#{cap_version}" unless capability

        provider = get_provider(cap_name, cap_version)
        raise "Provider not found for capability: #{cap_name} v#{cap_version}" unless provider

        capability_instances << capability
        capability_providers << provider
      end

      # Create the composed capability
      dependencies = capabilities.map do |cap_spec|
        {
          name: cap_spec[:name],
          version: cap_spec[:version] || get_latest_version(cap_spec[:name])
        }
      end

      composed_capability = CapabilitySpecification.new(
        name: name,
        description: description,
        version: version,
        inputs: inputs,
        outputs: outputs,
        dependencies: dependencies
      )

      # Create the composed provider
      composed_provider = CapabilityProvider.new(
        capability: composed_capability,
        implementation: lambda do |inputs|
          # Call the composition function with the individual providers and inputs
          compose_fn.call(capability_providers, inputs)
        end
      )

      # Register the composed capability. Its identity is its compose_fn
      # and its parts' content hashes: the provider above is the same
      # wrapper for every composition
      validate_capability!(composed_capability)
      identity = {"scheme" => ContentIdentity::SCHEME, "compose_fn" => ContentIdentity.of_callable(compose_fn),
                  "dependencies" => dependencies.map { |dep| [dep[:name], dep[:version], content_hash(dep[:name], dep[:version])] }}
      hash = self.class.content_hash(composed_capability, nil, composition: identity)
      @lock.synchronize { store(composed_capability, composed_provider, hash, standard: false) }
    end

    # Clear all registered capabilities
    # @return [void]
    def clear
      @lock.synchronize do
        @capabilities = {}
        @providers = {}
        @hashes = {}
        @standard = {}
      end
    end

    private

    # Stores a capability under its content hash, by the rules in {#register}
    def store(capability, provider, hash, standard:)
      name = capability.name
      version = capability.version
      existing = @hashes.dig(name, version)
      if existing && existing != hash
        return @capabilities[name][version] if standard && !standard?(name, version)
        raise Errors::CapabilityConflictError.new(name, version) unless standard?(name, version) && !standard

        Agentic.logger.info("#{name} v#{version} replaces the standard capability of that name and version")
      end

      (@hashes[name] ||= {})[version] = hash
      (@standard[name] ||= {})[version] = standard && (existing.nil? || standard?(name, version))

      # Store by name and version
      # Delete before storing so a re-registered version moves to the end of
      # insertion order, which is how get_latest_version breaks ties.
      @capabilities[name] ||= {}
      @capabilities[name].delete(version)
      @capabilities[name][version] = capability

      # Track the provider
      @providers[name] ||= {}
      @providers[name][version] = provider

      # Log the registration
      Agentic.logger.info("Registered capability: #{name} v#{version}")

      capability
    end

    def validate_capability!(capability)
      # Validate the capability specification
      raise "Capability must be a CapabilitySpecification" unless capability.is_a?(CapabilitySpecification)
      raise "Capability name cannot be empty" if capability.name.nil? || capability.name.empty?
      raise "Capability version cannot be empty" if capability.version.nil? || capability.version.empty?
    end

    def validate_implementation!(capability, provider)
      implementation = provider.implementation if provider.respond_to?(:implementation)
      if implementation.is_a?(Proc) && !ContentIdentity.identifiable?(implementation)
        raise ArgumentError, "#{capability.name}'s implementation has no source of its own (a composed, curried or method Proc), " \
          "so a change to it couldn't be seen: wrap it in a lambda"
      end
      return if implementation.nil? || implementation.is_a?(Proc) || implementation.is_a?(Class)

      raise ArgumentError, "#{capability.name}'s implementation must be a Proc or a Class, got #{implementation.class}"
    end

    def get_latest_version(name)
      return nil unless @capabilities[name]

      # Reversed so a tie ("1.0" next to "1.0.0") goes to the later
      # registration, the same way re-registering an identical key replaces it.
      @capabilities[name].keys.reverse.max { |a, b| compare_versions(a, b) }
    end

    def matches_criteria?(capability, criteria)
      # Check if a capability matches the given criteria
      criteria.all? do |key, value|
        case key
        when :name, "name"
          capability.name == value
        when :version, "version"
          capability.version == value
        when :min_version, "min_version"
          version_bound?(value) && compare_versions(capability.version, value) >= 0
        when :max_version, "max_version"
          version_bound?(value) && compare_versions(capability.version, value) <= 0
        when :has_input, "has_input"
          capability.inputs.key?(value.to_sym) || capability.inputs.key?(value.to_s)
        when :has_output, "has_output"
          capability.outputs.key?(value.to_sym) || capability.outputs.key?(value.to_s)
        when :has_dependency, "has_dependency"
          capability.dependencies.any? { |dep| dep[:name] == value || dep["name"] == value }
        else
          # Any other key must name one of the specification's data attributes.
          # Criteria can arrive from a filter hash an LLM helped build, so an
          # unknown key means "no match", never an open method call.
          QUERYABLE_ATTRIBUTES.include?(key.to_sym) && capability.public_send(key) == value
        end
      end
    end

    # A min_version/max_version bound must be dotted digits. Anything else
    # (nil, "", "latest") would read as 0.0.0 and silently widen or empty the
    # filter, so it matches nothing, like an unknown criteria key.
    def version_bound?(value)
      value.is_a?(String) && VERSION_BOUND.match?(value)
    end

    # Compare two dotted version strings segment by segment. A missing
    # segment counts as 0, so "1.0" == "1.0.0" and "2" > "1.9.9" instead of
    # comparing an Integer with nil.
    def compare_versions(version_a, version_b)
      a_parts = version_a.split(".").map(&:to_i)
      b_parts = version_b.split(".").map(&:to_i)
      width = [a_parts.size, b_parts.size].max

      a_parts.fill(0, a_parts.size...width) <=> b_parts.fill(0, b_parts.size...width)
    end
  end
end
