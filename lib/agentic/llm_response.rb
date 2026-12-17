# frozen_string_literal: true

module Agentic
  # Value object representing a response from an LLM: the content, or why
  # there is none (a refusal or an error), plus the turn's token usage and
  # tool activity.
  class LlmResponse
    # @return [Hash, Array, String, nil] The content: parsed JSON when the
    #   call asked for structured output, the reply text otherwise
    attr_reader :content

    # @return [String, nil] The refusal message, if the LLM refused the request
    attr_reader :refusal
    alias_method :refusal_reason, :refusal

    # @return [Hash, nil] The final RubyLLM message as RubyLLM serializes it
    #   (RubyLLM::Message#to_h), plus :tool_results and :tool_denied; nil
    #   when the call failed before a reply arrived. For debugging; read
    #   {#content}, {#stats} and {#tool_results} instead
    attr_reader :raw_response

    # @return [Agentic::Errors::LlmError, nil] The error object, if an error occurred
    attr_reader :error

    # @return [Agentic::Errors::LlmRefusalError, nil] The refusal error object, if the LLM refused the request
    attr_reader :refusal_error

    # @return [GenerationStats, nil] Token usage and model; nil when no reply arrived
    attr_reader :stats

    # @return [Array<String>] Tool output from the turn, verbatim and in call order
    attr_reader :tool_results

    # Initializes a new LlmResponse
    # @param content [Hash, Array, String, nil] The content
    # @param turn [ChatTurn, nil] The chat turn the content came from
    # @param refusal [String, nil] The refusal message
    # @param refusal_error [Agentic::Errors::LlmRefusalError, nil] The refusal error object
    # @param error [Agentic::Errors::LlmError, nil] The error object
    def initialize(content: nil, turn: nil, refusal: nil, refusal_error: nil, error: nil)
      @content = content
      @refusal = refusal
      @refusal_error = refusal_error
      @error = error
      @raw_response = turn&.to_h
      @stats = turn&.stats
      @tool_results = turn ? Array(turn.tool_results) : []
      @tool_denied = turn ? turn.denied? : false
    end

    # Creates a successful response
    # @param content [Hash, Array, String, nil] The content
    # @param turn [ChatTurn, nil] The chat turn the content came from
    # @return [LlmResponse] A successful response
    def self.success(content, turn: nil)
      new(content: content, turn: turn)
    end

    # Creates a refusal response
    # @param refusal [String] The refusal message
    # @param refusal_error [Agentic::Errors::LlmRefusalError, nil] The refusal error object
    # @param turn [ChatTurn, nil] The chat turn that was refused
    # @return [LlmResponse] A refusal response
    def self.refusal(refusal, refusal_error = nil, turn: nil)
      new(refusal: refusal, refusal_error: refusal_error, turn: turn)
    end

    # Creates an error response
    # @param error [Agentic::Errors::LlmError] The error that occurred
    # @param turn [ChatTurn, nil] The chat turn, if a reply arrived before the error
    # @return [LlmResponse] An error response
    def self.error(error, turn: nil)
      new(error: error, turn: turn)
    end

    # Whether a person denied one of the turn's tool calls
    # @return [Boolean]
    def tool_denied?
      @tool_denied
    end

    # Checks if the response was successful
    # @return [Boolean] True if the response was successful
    def successful?
      !refused? && !error?
    end
    alias_method :success?, :successful?

    # Checks if the request was refused
    # @return [Boolean] True if the request was refused
    def refused?
      !@refusal.nil? || !@refusal_error.nil?
    end
    alias_method :refusal?, :refused?

    # Gets the refusal category if available
    # @return [Symbol, nil] The refusal category, or nil if not refused
    def refusal_category
      @refusal_error&.refusal_category
    end

    # Checks if the refusal can be retried with modifications
    # @return [Boolean] True if the refusal can be retried with modifications, false otherwise
    def retryable_refusal?
      @refusal_error&.retryable_with_modifications? || false
    end

    # Checks if an error occurred
    # @return [Boolean] True if an error occurred
    def error?
      !@error.nil?
    end

    # Raises the error if one occurred
    # @return [void]
    # @raise [Agentic::Errors::LlmError] If an error occurred
    def raise_if_error!
      raise @error if error?
    end

    # Converts the response to a hash
    # @return [Hash] The response as a hash
    def to_h
      base = {stats: @stats&.to_h}

      if error?
        base.merge({
          error: {
            message: @error.message,
            type: @error.class.name
          },
          content: nil,
          refusal: nil,
          refusal_category: nil
        })
      elsif refused?
        refusal_info = {
          refusal: @refusal,
          content: nil,
          error: nil
        }

        # Add refusal category if available
        if @refusal_error
          refusal_info[:refusal_category] = @refusal_error.refusal_category
          refusal_info[:retryable] = @refusal_error.retryable_with_modifications?
        end

        base.merge(refusal_info)
      else
        base.merge({
          content: @content,
          refusal: nil,
          error: nil,
          refusal_category: nil
        })
      end
    end
  end
end
