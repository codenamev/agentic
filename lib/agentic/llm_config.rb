# frozen_string_literal: true

module Agentic
  # Which model answers an LLM call, through which provider, and with what
  # sampling settings. RubyLlmChat turns it into a RubyLLM::Chat.
  #
  # @example OpenAI (the default model)
  #   Agentic::LlmConfig.new
  #
  # @example Anthropic, with the key set through RubyLLM
  #   RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }
  #   Agentic::LlmConfig.new(model: "claude-sonnet-5-5", provider: :anthropic)
  class LlmConfig
    # The model used when none is named, and the one `agentic config init`
    # writes. Check its shutdown date when updating ruby_llm:
    # https://developers.openai.com/api/docs/deprecations
    DEFAULT_MODEL = "gpt-6-luna"

    # Settings LlmConfig has its own attribute for; anything else handed to
    # {#merge} lands in {#additional_options}
    ATTRIBUTES = %i[model provider protocol max_tokens temperature top_p frequency_penalty presence_penalty].freeze

    # @return [String] The model to use for LLM requests
    attr_accessor :model

    # @return [Symbol, nil] The RubyLLM wire protocol (:responses,
    #   :chat_completions, ...); nil keeps RubyLLM's default (Responses, for
    #   OpenAI)
    attr_reader :protocol

    # @return [Symbol, nil] The RubyLLM provider slug (:openai, :anthropic,
    #   :gemini, :ollama, ...). nil lets RubyLLM resolve it from its model
    #   registry, or :openai when a custom OpenAI-compatible base URL is set
    attr_reader :provider

    # @return [Integer, nil] The maximum number of tokens to generate
    attr_accessor :max_tokens

    # @return [Float, nil] The temperature parameter; sent only when set.
    #   OpenAI's reasoning models, the default included, don't support it
    #   unless reasoning effort is "none"
    attr_accessor :temperature

    # @return [Float, nil] The top_p parameter (nucleus sampling); sent only when set
    attr_accessor :top_p

    # @return [Float, nil] The frequency penalty; sent only when set
    attr_accessor :frequency_penalty

    # @return [Float, nil] The presence penalty; sent only when set
    attr_accessor :presence_penalty

    # @return [Hash] Extra request fields in the provider's own vocabulary,
    #   merged into the request payload as-is (RubyLLM's with_provider_options)
    attr_accessor :additional_options

    # Initializes a new LLM configuration
    # @param model [String] The model to use
    # @param provider [Symbol, String, nil] The RubyLLM provider; nil resolves it from the model
    # @param max_tokens [Integer, nil] The maximum number of tokens to generate
    # @param temperature [Float, nil] The temperature parameter (0.0-2.0); nil leaves it unsent
    # @param top_p [Float, nil] The top_p parameter (0.0-1.0); nil leaves it unsent
    # @param frequency_penalty [Float, nil] The frequency penalty (-2.0-2.0); nil leaves it unsent
    # @param presence_penalty [Float, nil] The presence penalty (-2.0-2.0); nil leaves it unsent
    # @param protocol [Symbol, String, nil] The RubyLLM wire protocol; nil chooses automatically
    # @param additional_options [Hash] Additional provider request fields
    def initialize(
      model: DEFAULT_MODEL,
      provider: nil,
      protocol: nil,
      max_tokens: nil,
      temperature: nil,
      top_p: nil,
      frequency_penalty: nil,
      presence_penalty: nil,
      additional_options: {}
    )
      @model = model
      self.provider = provider
      self.protocol = protocol
      @max_tokens = max_tokens
      @temperature = temperature
      @top_p = top_p
      @frequency_penalty = frequency_penalty
      @presence_penalty = presence_penalty
      @additional_options = additional_options
    end

    # @param value [Symbol, String, nil] the RubyLLM wire protocol
    # @return [void]
    def protocol=(value)
      @protocol = value.nil? ? nil : value.to_s.strip.downcase.to_sym
    end

    # @param value [Symbol, String, nil] the RubyLLM provider slug
    # @return [void]
    def provider=(value)
      @provider = value.nil? ? nil : value.to_s.strip.downcase.to_sym
    end

    # Request fields RubyLLM has no dedicated setter for: the sampling
    # penalties and top_p that were set, plus {#additional_options}. Unset
    # ones stay out, because Anthropic and others reject them.
    # @return [Hash{Symbol=>Object}]
    def provider_options
      {top_p: @top_p, frequency_penalty: @frequency_penalty, presence_penalty: @presence_penalty}
        .compact
        .merge(@additional_options.to_h.transform_keys(&:to_sym))
    end

    # A copy with some settings overridden. Keys naming an attribute replace
    # it; any other key is added to {#additional_options}.
    # @param overrides [Hash] settings for this one call
    # @return [LlmConfig] a new configuration; self is left unchanged
    def merge(overrides)
      return self if overrides.nil? || overrides.empty?

      overrides = overrides.transform_keys(&:to_sym)
      known = overrides.slice(*ATTRIBUTES)
      extra = overrides.except(*ATTRIBUTES)

      copy = dup
      known.each { |name, value| copy.public_send(:"#{name}=", value) }
      copy.additional_options = @additional_options.to_h.merge(extra) unless extra.empty?
      copy
    end
  end
end
