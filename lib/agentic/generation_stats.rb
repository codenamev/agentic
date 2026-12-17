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

    # @return [Hash] The raw statistics from the API
    attr_reader :raw_stats

    # @return [String, nil] The model that produced the generation, as the
    #   provider reported it (an alias resolves to the dated id), nil when
    #   the response didn't say
    attr_reader :model

    # Initializes a new generation statistics object
    # @param id [String] The ID of the generation
    # @param prompt_tokens [Integer] The number of prompt tokens
    # @param completion_tokens [Integer] The number of completion tokens
    # @param total_tokens [Integer] The total number of tokens
    # @param raw_stats [Hash] The raw statistics from the API
    # @param usage_reported [Boolean] Whether the provider reported token usage;
    #   false when the counts are zero-filled placeholders
    # @param model [String, nil] The model that produced the generation
    def initialize(id:, prompt_tokens:, completion_tokens:, total_tokens:, raw_stats: {}, usage_reported: true, model: nil)
      @id = id
      @model = model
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
        model: @model
      }.compact
    end

    # Creates a GenerationStats object from an API response. A response with no
    # usage block yields zero counts and {#usage_reported?} false.
    # @param response [Hash] The API response
    # @return [GenerationStats] A new generation statistics object
    def self.from_response(response)
      reported = response&.dig("usage").is_a?(Hash)
      usage = reported ? response["usage"] : {}

      new(
        id: response&.dig("id") || "",
        prompt_tokens: usage["prompt_tokens"] || 0,
        completion_tokens: usage["completion_tokens"] || 0,
        total_tokens: usage["total_tokens"] || 0,
        raw_stats: response || {},
        usage_reported: reported,
        model: response&.dig("model")
      )
    end
  end
end
