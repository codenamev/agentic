# frozen_string_literal: true

module Agentic
  # Value object representing statistics for an LLM generation
  class GenerationStats
    # @return [String] The ID of the generation
    attr_reader :id

    # @return [Integer] The number of prompt tokens
    attr_reader :prompt_tokens

    # @return [Integer] The number of completion tokens
    attr_reader :completion_tokens

    # @return [Integer] The total number of tokens
    attr_reader :total_tokens

    # @return [Hash] The provider's own usage block, when its response body
    #   was available ({} otherwise)
    attr_reader :raw_stats

    # @return [String, nil] The model that produced the generation, as the
    #   provider reported it (an alias resolves to the dated id), nil when
    #   the response didn't say
    attr_reader :model

    # @return [Float, nil] What the generation cost in USD, as RubyLLM priced
    #   it; nil when the model has no known pricing (never a false zero)
    attr_reader :cost

    # @return [String, nil] Why the reply ended ("stop", "max_tokens", ...);
    #   "max_tokens" means it was cut off by the output limit. nil when unknown
    attr_reader :finish_reason

    # Initializes a new generation statistics object
    # @param id [String] The ID of the generation
    # @param prompt_tokens [Integer] The number of prompt tokens
    # @param completion_tokens [Integer] The number of completion tokens
    # @param total_tokens [Integer] The total number of tokens
    # @param raw_stats [Hash] The provider's own usage block
    # @param usage_reported [Boolean] Whether the provider reported token usage;
    #   false when the counts are zero-filled placeholders
    # @param model [String, nil] The model that produced the generation
    # @param cost [Float, nil] USD, nil when unknown
    # @param finish_reason [String, nil] why the reply ended, nil when unknown
    def initialize(id:, prompt_tokens:, completion_tokens:, total_tokens:, raw_stats: {}, usage_reported: true, model: nil, cost: nil, finish_reason: nil)
      @id = id
      @finish_reason = finish_reason
      @model = model
      @cost = cost
      @prompt_tokens = prompt_tokens
      @completion_tokens = completion_tokens
      @total_tokens = total_tokens
      @raw_stats = raw_stats
      @usage_reported = usage_reported
    end

    # Whether the provider reported token usage. When false, the token readers
    # return 0 as a placeholder, not a measurement: unknown is not free.
    # @return [Boolean]
    def usage_reported?
      @usage_reported
    end

    # Returns a hash representation of the generation statistics
    # @return [Hash] The generation statistics as a hash
    def to_h
      {
        id: @id,
        prompt_tokens: @prompt_tokens,
        completion_tokens: @completion_tokens,
        total_tokens: @total_tokens,
        model: @model,
        cost: @cost,
        finish_reason: @finish_reason
      }.compact
    end

    # Creates a GenerationStats object from a chat turn. A turn whose
    # provider reported no usage yields zero counts and {#usage_reported?}
    # false.
    # @param turn [ChatTurn] the turn RubyLlmChat ran
    # @return [GenerationStats] A new generation statistics object
    def self.from_turn(turn)
      input = turn.input_tokens
      output = turn.output_tokens
      body = turn.provider_body

      new(
        id: body&.fetch("id", nil).to_s,
        prompt_tokens: input || 0,
        completion_tokens: output || 0,
        total_tokens: input.to_i + output.to_i,
        raw_stats: body&.fetch("usage", nil) || {},
        usage_reported: turn.usage_reported?,
        model: turn.model,
        cost: turn.respond_to?(:cost) ? turn.cost : nil,
        finish_reason: turn.respond_to?(:finish_reason) ? turn.finish_reason : nil
      )
    end
  end
end
