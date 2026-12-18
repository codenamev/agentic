# frozen_string_literal: true

require "digest"
require "json"

module Agentic
  # What a task's agent ran with: its capabilities (name and version) plus
  # the model and provider of its LLM (ADR-025 point 1).
  #
  # A Composition is an immutable value. Capabilities are kept sorted by
  # name, so the same parts always give the same {#id}: the first 12 hex
  # characters of the SHA-256 of the canonical JSON of {#to_h}.
  #
  # Compositions compete within a signature (see {.signature}): the slot
  # being filled, named by the task's requirement names and role.
  #
  # @example
  #   composition = Agentic::Composition.new(
  #     capabilities: [{name: "web_search", version: "1.0.0"}],
  #     model: "gpt-4o-mini", provider: :openai
  #   )
  #   composition.id # => "3f9a0c1d2e4b" (stable for these parts)
  #
  # @!attribute [r] capabilities
  #   @return [Array<Hash{Symbol=>String}>] {name:, version:} pairs, sorted by name
  # @!attribute [r] model
  #   @return [String, nil] the model the agent's LLM uses
  # @!attribute [r] provider
  #   @return [String, nil] the RubyLLM provider slug; nil lets RubyLLM resolve it
  Composition = Data.define(:capabilities, :model, :provider) do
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

    # Rebuilds a composition from {#to_h} output, with String or Symbol keys
    # (a journal replays with Symbol keys, a ledger file holds Strings).
    # @param hash [Hash] capabilities:, model:, provider:
    # @return [Composition]
    def self.from_h(hash)
      hash = hash.to_h.transform_keys(&:to_sym)
      new(capabilities: hash[:capabilities] || [], model: hash[:model], provider: hash[:provider])
    end

    # @param capabilities [Array<Hash>] {name:, version:} pairs (String or Symbol keys)
    # @param model [String, nil] the model
    # @param provider [String, Symbol, nil] the provider slug
    def initialize(capabilities: [], model: nil, provider: nil)
      normalized = Array(capabilities).map do |capability|
        capability = capability.to_h.transform_keys(&:to_sym)
        {name: capability[:name].to_s, version: capability[:version]&.to_s}.freeze
      end
      sorted = normalized.uniq.sort_by { |capability| [capability[:name], capability[:version].to_s] }.freeze

      super(
        capabilities: sorted,
        model: model&.to_s,
        provider: (provider.nil? || provider.to_s.empty?) ? nil : provider.to_s
      )
    end

    # @return [String] first 12 hex characters of the SHA-256 of {#to_h} as JSON
    def id
      Digest::SHA256.hexdigest(JSON.generate(to_h))[0, 12]
    end

    # A copy with another model (and provider).
    # @param model [String, nil]
    # @param provider [String, Symbol, nil]
    # @return [Composition]
    def with_model(model, provider)
      self.class.new(capabilities: capabilities, model: model, provider: provider)
    end

    # A copy with one capability at another version.
    # @param name [String] the capability to change
    # @param version [String] its new version
    # @return [Composition]
    def with_capability_version(name, version)
      swapped = capabilities.map { |c| (c[:name] == name) ? {name: name, version: version} : c }
      self.class.new(capabilities: swapped, model: model, provider: provider)
    end

    # @return [Hash] {capabilities:, model:, provider:}, the canonical form
    def to_h
      {capabilities: capabilities.map(&:dup), model: model, provider: provider}
    end

    # @return [String] short human form, e.g. "web_search@1.0.0 on gpt-4o-mini"
    def to_s
      parts = capabilities.map { |c| "#{c[:name]}@#{c[:version]}" }
      parts = ["no capabilities"] if parts.empty?
      model ? "#{parts.join(", ")} on #{model}" : parts.join(", ")
    end
  end
end
