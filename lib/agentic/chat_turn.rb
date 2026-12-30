# frozen_string_literal: true

require "json"

module Agentic
  # What one RubyLlmChat#run produced: the model's final message, what its
  # tools returned, and the turn's token usage summed over every provider
  # request it made (one per tool round).
  #
  # @!attribute [r] message
  #   @return [RubyLLM::Message] the model's final reply
  # @!attribute [r] tool_results
  #   @return [Array<String>] each tool's output, verbatim and in call order
  # @!attribute [r] input_tokens
  #   @return [Integer, nil] prompt tokens for the whole turn; nil when unknown
  # @!attribute [r] output_tokens
  #   @return [Integer, nil] completion tokens for the whole turn; nil when unknown
  # @!attribute [r] denied
  #   @return [Boolean] whether a person denied one of the turn's tool calls
  # @!attribute [r] cost
  #   @return [Float, nil] USD for every provider request the turn made
  #     (RubyLLM's Chat#cost total); nil when RubyLLM can't price the
  #     model. Unknown is never zero.
  ChatTurn = Data.define(:message, :tool_results, :input_tokens, :output_tokens, :denied, :cost) do
    # @param message [RubyLLM::Message] the model's final reply
    # @param tool_results [Array<String>] each tool's output
    # @param input_tokens [Integer, nil] prompt tokens; nil when unknown
    # @param output_tokens [Integer, nil] completion tokens; nil when unknown
    # @param denied [Boolean] whether a person denied a tool call
    # @param cost [Float, nil] USD for the turn; nil when unknown
    def initialize(message:, tool_results: [], input_tokens: nil, output_tokens: nil, denied: false, cost: nil)
      super
    end

    # @return [String, nil] the reply text
    def content
      text = message.content
      (text.is_a?(Hash) || text.is_a?(Array)) ? JSON.generate(text) : text
    end

    # The reply as structured output. Uses RubyLLM's Message#parsed (which
    # skips commentary some providers put before the final answer) when the
    # message has it.
    # @return [Hash, Array, nil] nil when the reply is empty
    # @raise [JSON::ParserError] when the reply isn't JSON
    def parsed_content
      raw = message.content
      return raw if raw.is_a?(Hash) || raw.is_a?(Array)
      return message.parsed if message.respond_to?(:parsed)
      return nil if raw.nil? || raw.to_s.empty?

      JSON.parse(raw)
    end

    # @return [String, nil] the model that answered, as the provider reported it
    def model
      message.model
    end

    # @return [String, nil] why the reply ended, as RubyLLM normalized it
    #   ("stop", "max_tokens", "tool_calls", ...); nil when unknown.
    #   "max_tokens" means the reply was cut off by the output limit, and
    #   "prompt_blocked" that Gemini rejected the prompt, so nothing answered
    def finish_reason
      body = provider_body
      return "prompt_blocked" if body&.dig("promptFeedback", "blockReason") && Array(body["candidates"]).empty?

      reason = message.respond_to?(:finish_reason) ? message.finish_reason : nil
      reason&.to_s
    end

    # @return [Boolean] whether a person denied one of the turn's tool calls
    def denied?
      denied == true
    end

    # @return [Boolean] whether the provider reported any token usage
    def usage_reported?
      !(input_tokens.nil? && output_tokens.nil?)
    end

    # The provider's response body, when RubyLLM kept it (a Faraday response
    # or a batch result Hash); nil for streamed or restored messages
    # @return [Hash, nil]
    def provider_body
      raw = message.respond_to?(:raw) ? message.raw : nil
      body = raw.respond_to?(:body) ? raw.body : raw
      body.is_a?(Hash) ? body : nil
    end

    # Best-effort refusal text. RubyLLM 2.2 folds an OpenAI refusal into the
    # message content and has no refusal field, so this reads OpenAI's
    # Chat Completions (`choices[0].message.refusal`) and Responses
    # (`output[].content[]` of type "refusal") bodies. Other providers'
    # refusals are not detected here; RubyLLM raises ContentFilterError for
    # the ones it recognizes.
    # @return [String, nil]
    def refusal
      body = provider_body
      return nil unless body

      body.dig("choices", 0, "message", "refusal") || responses_refusal(body)
    end

    # @return [GenerationStats] token usage and model for this turn
    def stats
      GenerationStats.from_turn(self)
    end

    # @return [Hash] the reply as RubyLLM serializes a message, plus the
    #   turn's tool results and denial flag
    def to_h
      base = message.respond_to?(:to_h) ? message.to_h : {content: content, model: model}
      base.merge(tool_results: tool_results, tool_denied: denied?)
    end

    private

    def responses_refusal(body)
      parts = Array(body["output"]).flat_map { |item| item.is_a?(Hash) ? Array(item["content"]) : [] }
      parts.find { |part| part.is_a?(Hash) && part["type"] == "refusal" }&.fetch("refusal", nil)
    end
  end
end
