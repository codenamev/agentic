# frozen_string_literal: true

require "net/http"
require "json"

module Agentic
  # Sends chat turns to an LLM through RubyLLM, with retries, a shared rate
  # limiter, and typed errors, and returns LlmResponse objects.
  #
  # RetryHandler is the only retry layer (ADR-027 point 6, #164): RubyLLM's
  # own retries are off in agentic's context. Every attempt of the last call
  # is kept in {#last_attempts}, which the journal records.
  class LlmClient
    # @return [RubyLlmChat] Builds and runs each turn's RubyLLM::Chat
    attr_reader :transport

    # @return [RetryHandler] The retry handler for transient errors
    attr_reader :retry_handler

    # @return [LlmConfig] Model, provider and sampling settings for every turn
    attr_reader :config

    # @return [Array<Hash>] every HTTP attempt of the last {#complete}:
    #   "attempt", "outcome" ("ok" or "error"), "error_type", "model" and
    #   "cost" (nil when unknown)
    attr_reader :last_attempts

    # Initializes a new LlmClient
    # @param config [LlmConfig] The configuration for the LLM
    # @param retry_config [RetryConfig, Hash] Configuration for the retry handler
    # @param limiter [RateLimit, nil] A credential-scoped concurrency ceiling;
    #   share one limiter across every client using the same API key
    # @param transport [RubyLlmChat, nil] the runner for each turn; nil (the
    #   default) builds one from Agentic.configuration. Trials pass their own
    #   to observe requests or offer per-condition tools
    # @raise [Errors::ConfigurationError] when no provider has credentials
    def initialize(config, retry_config = {}, limiter: nil, transport: nil)
      configuration = Agentic.configuration
      configuration.validate!
      @limiter = limiter

      @transport = transport || RubyLlmChat.from_configuration(configuration)
      @config = config
      @last_turn = nil
      @last_attempts = []

      # Convert retry_config to RetryHandler
      @retry_handler = if retry_config.respond_to?(:to_handler)
        retry_config.to_handler
      elsif retry_config.is_a?(Hash)
        RetryHandler.new(**retry_config)
      else
        retry_config
      end
    end

    # Sends a completion request to the LLM
    # @param messages [Array<Hash>] The messages to send
    # @param output_schema [Agentic::StructuredOutputs::Schema, nil] Optional schema for structured output
    # @param fail_on_error [Boolean] Whether to raise errors or return them as part of the response
    # @param use_retries [Boolean] Whether to retry on transient errors
    # @param stream_callback [Proc] Optional callback for streaming tokens/progress;
    #   called with (:token_received, delta) per streamed chunk and
    #   (:stream_complete, text) at the end. Streams only with an output_schema
    # @param options [Hash] Overrides for this call: LlmConfig attributes
    #   (model:, provider:, temperature:, ...) or extra provider request fields
    # @param tool_resume [Hash, nil] "answers" and "chat_state" from
    #   ToolAnswers.resolve, handed to the transport so a chat a tool paused
    #   (ADR-023 point 7) carries on instead of starting over
    # @param tools [Boolean] false runs this call without the transport's tools
    # @return [LlmResponse] The structured response from the LLM
    # @raise [Errors::ToolInputRequiredError] when a tool pauses the chat for
    #   a person; never wrapped, retried, or turned into an error response
    def complete(messages, output_schema: nil, fail_on_error: false, use_retries: true, stream_callback: nil, options: {}, tool_resume: nil, tools: true)
      request = {
        messages: messages,
        config: @config.merge(options),
        schema: output_schema
      }
      request[:tool_resume] = tool_resume if tool_resume
      request[:tools] = false unless tools
      stream = (stream_callback && output_schema) ? stream_callback : nil

      @last_attempts = []
      execution_method = use_retries ? method(:with_retry) : method(:attempt)

      if @limiter
        @limiter.acquire { execution_method.call(request, fail_on_error, stream) }
      else
        execution_method.call(request, fail_on_error, stream)
      end
    end

    private

    # Executes the API call with retries for transient errors
    # @param request [Hash] RubyLlmChat#run arguments
    # @param fail_on_error [Boolean] Whether to raise errors or return them as part of the response
    # @param stream_callback [Proc, nil] Optional callback for streaming tokens/progress
    # @return [LlmResponse] The structured response from the LLM
    def with_retry(request, fail_on_error, stream_callback)
      retry_handler.with_retry do
        # Raise every failure, so RetryHandler sees it and can retry it
        attempt(request, true, stream_callback)
      end
    rescue Errors::LlmRefusalError => e
      raise if fail_on_error

      LlmResponse.refusal(e.refusal_message, e, turn: @last_turn)
    rescue Errors::LlmError => e
      # Retries are exhausted or the error isn't retryable; each attempt
      # already logged its error, sanitized
      handle_error(e, fail_on_error)
    end

    # One attempt, recorded in {#last_attempts}
    # @param request [Hash] RubyLlmChat#run arguments
    # @param fail_on_error [Boolean]
    # @param stream_callback [Proc, nil]
    # @return [LlmResponse]
    def attempt(request, fail_on_error, stream_callback)
      response = without_retry(request, fail_on_error, stream_callback)
      note_attempt(response.respond_to?(:error) ? response.error : nil)
      response
    rescue Errors::ToolInputRequiredError
      raise
    rescue => e
      note_attempt(e)
      raise
    end

    # @param error [Exception, nil]
    # @return [void]
    def note_attempt(error)
      turn = @last_turn
      cost = turn.cost if turn.respond_to?(:cost)
      @last_attempts << {"attempt" => @last_attempts.size + 1, "outcome" => error ? "error" : "ok",
                         "error_type" => error&.class&.name, "model" => turn.respond_to?(:model) ? turn.model : nil,
                         "cost" => cost.is_a?(Numeric) ? cost : nil}
    end

    # Executes the API call without retries
    # @param request [Hash] RubyLlmChat#run arguments
    # @param fail_on_error [Boolean] Whether to raise errors or return them as part of the response
    # @param stream_callback [Proc, nil] Optional callback for streaming tokens/progress
    # @return [LlmResponse] The structured response from the LLM
    def without_retry(request, fail_on_error, stream_callback)
      @last_turn = nil
      @last_turn = run_turn(request, stream_callback)

      if (refusal = @last_turn.refusal)
        return handle_refusal(refusal, request[:messages], fail_on_error)
      end

      return LlmResponse.success(@last_turn.content, turn: @last_turn) unless request[:schema]

      structured_response(fail_on_error)
    rescue Errors::ToolInputRequiredError
      # A person has to answer before the chat can go on; the orchestrator
      # pauses the task on this, so it must reach it untouched
      raise
    rescue Net::ReadTimeout, Net::OpenTimeout => e
      error = Errors::LlmTimeoutError.new("Request to LLM timed out: #{e.message}", context: {timeout_type: e.class.name})
      Agentic.logger.error(error.safe_message)
      handle_error(error, fail_on_error)
    rescue Errors::LlmError => e
      # Already typed (refusal/parse here, or auth/rate-limit/timeout from
      # RubyLlmChat); rewrapping would hide the type from RetryHandler
      Agentic.logger.error("LLM API error: #{e.safe_message}") unless e.is_a?(Errors::LlmRefusalError) || e.is_a?(Errors::LlmParseError)
      handle_error(e, fail_on_error)
    rescue => e
      if (typed = RubyLlmErrorMap.translate(e))
        Agentic.logger.error("LLM API error: #{typed.safe_message}")
        return handle_error(typed, fail_on_error)
      end

      error = Errors::LlmError.new("Unexpected error in LLM request: #{e.message}", context: {error_class: e.class.name, environment: EnvironmentalCause.of(e) || EnvironmentalCause.of_reply(e)})
      Agentic.logger.error("#{error.safe_message}\n#{Array(e.backtrace).join("\n")}")
      handle_error(error, fail_on_error)
    end

    # Runs the turn, streaming text deltas to the callback when there is one
    # @param request [Hash] RubyLlmChat#run arguments
    # @param stream_callback [Proc, nil]
    # @return [ChatTurn]
    def run_turn(request, stream_callback)
      return transport.run(**request) unless stream_callback

      turn = transport.run(**request) { |text| stream_callback.call(:token_received, text) }
      stream_callback.call(:stream_complete, turn.content.to_s)
      turn
    end

    # @param fail_on_error [Boolean]
    # @return [LlmResponse] the parsed structured content, or a parse error
    def structured_response(fail_on_error)
      content = @last_turn.parsed_content
      if content.nil?
        error = Errors::LlmParseError.new("Empty content returned from LLM", response: @last_turn.to_h)
        error.log_securely(Agentic.logger) if error.respond_to?(:log_securely)
        return handle_error(error, fail_on_error)
      end

      LlmResponse.success(content, turn: @last_turn)
    rescue JSON::ParserError => e
      error = Errors::LlmParseError.new(
        "Failed to parse JSON response: #{e.message}",
        parse_exception: e,
        response: @last_turn.to_h
      )
      error.log_securely(Agentic.logger) if error.respond_to?(:log_securely)
      handle_error(error, fail_on_error)
    end

    # @param refusal [String] the provider's refusal text
    # @param messages [Array<Hash>] the request's messages, for the error's context
    # @param fail_on_error [Boolean]
    # @return [LlmResponse] a refusal response
    # @raise [Errors::LlmRefusalError] when fail_on_error is true
    def handle_refusal(refusal, messages, fail_on_error)
      refusal_error = Errors::LlmRefusalError.new(
        refusal,
        response: @last_turn.to_h,
        context: {input_messages: extract_message_content(messages)}
      )

      # Use secure logging for refusal messages
      if refusal_error.respond_to?(:log_securely)
        refusal_error.log_securely(Agentic.logger)
      else
        safe_refusal = Security::Config.sanitizer.sanitize_error(refusal)
        Agentic.logger.warn("LLM refused the request: #{safe_refusal} (Category: #{refusal_error.refusal_category})")
      end

      raise refusal_error if fail_on_error

      LlmResponse.refusal(refusal, refusal_error, turn: @last_turn)
    end

    # Extracts content from messages for logging purposes with security sanitization
    # @param messages [Array<Hash>] The messages
    # @return [Array<String>] The extracted content, sanitized for logging
    def extract_message_content(messages)
      return [] if messages.nil?

      messages.map do |msg|
        content = msg[:content] || msg["content"]
        role = msg[:role] || msg["role"]

        if content
          # Sanitize content for LLM logging context
          sanitized_content = Security::Config.sanitizer.sanitize_llm_content(content)
          # Truncate after sanitization
          truncated = sanitized_content.to_s[0..100]
          truncated += "..." if sanitized_content.to_s.length > 100
          "#{role}: #{truncated}"
        else
          "#{role}: [no content]"
        end
      end
    end

    # Handles an error based on whether to fail or return it in the response
    # @param error [Agentic::Errors::LlmError] The error to handle
    # @param fail_on_error [Boolean] Whether to raise the error
    # @return [LlmResponse] An error response if fail_on_error is false
    # @raise [Agentic::Errors::LlmError] If fail_on_error is true
    def handle_error(error, fail_on_error)
      raise error if fail_on_error
      LlmResponse.error(error, turn: @last_turn)
    end
  end
end
