# frozen_string_literal: true

require "time"

module Agentic
  # Translates RubyLLM (and Faraday transport) exceptions into agentic's typed
  # LLM errors, so RetryHandler and callers can branch on
  # Errors::LlmAuthenticationError, Errors::LlmRateLimitError, etc. whichever
  # provider answered.
  #
  # Classes are looked up by name at call time so this file loads (and its
  # specs run) whether or not ruby_llm has been required yet.
  module RubyLlmErrorMap
    # Ordered: more specific RubyLLM classes first. UnsupportedParameterError
    # subclasses BadRequestError, so it must precede it.
    MAPPING = [
      # A plain StandardError in ruby_llm 2.2, raised by the tool loop itself
      ["RubyLLM::ToolRoundLimitError", :tool_round_limit],
      # A tool call cut off by max_tokens: truncation (a ToolCallParseError, so first)
      ["RubyLLM::ToolCallTruncatedError", :truncated],
      ["RubyLLM::ToolCallParseError", :parse],
      ["RubyLLM::UnauthorizedError", :authentication],
      ["RubyLLM::ForbiddenError", :authentication],
      ["RubyLLM::PaymentRequiredError", :authentication],
      ["RubyLLM::RateLimitError", :rate_limit],
      ["RubyLLM::UnsupportedParameterError", :invalid_request],
      ["RubyLLM::ContextLengthExceededError", :invalid_request],
      ["RubyLLM::BadRequestError", :invalid_request],
      ["RubyLLM::ContentFilterError", :refusal],
      ["RubyLLM::OverloadedError", :server],
      ["RubyLLM::ServiceUnavailableError", :server],
      ["RubyLLM::ServerError", :server],
      ["RubyLLM::ConnectionError", :connection],
      # Plain StandardError subclasses in ruby_llm 2.x, not RubyLLM::Error
      ["RubyLLM::CancelledError", :cancelled],
      ["RubyLLM::ModelNotFoundError", :invalid_request],
      ["RubyLLM::ConfigurationError", :authentication],
      ["Faraday::TimeoutError", :timeout],
      ["Faraday::ConnectionFailed", :network],
      # Any other RubyLLM error (404, 409, 413, 422 ...): by its HTTP status
      ["RubyLLM::Error", :http],
      # Any other Faraday error RubyLLM lets through: typed by HTTP status
      ["Faraday::Error", :http]
    ].freeze

    # HTTP status to error kind. Any other 4xx is an invalid request: the
    # composition's error (Outcome). 5xx and 529 are server errors
    HTTP_STATUS_KINDS = {
      429 => :rate_limit,
      401 => :authentication,
      402 => :authentication,
      403 => :authentication,
      # The request never got an answer: not the composition's doing
      408 => :timeout,
      425 => :timeout,
      499 => :cancelled
    }.freeze

    module_function

    # @param error [Exception] the exception raised by RubyLLM or Faraday
    # @return [Errors::LlmError, nil] the typed agentic error, or nil when the
    #   exception isn't one this map knows (let it propagate unchanged)
    def translate(error)
      return error if error.is_a?(Errors::LlmError)

      kind = kind_for(error)
      return nil unless kind

      build(kind, error)
    end

    # @param error [Exception]
    # @return [Symbol, nil]
    def kind_for(error)
      MAPPING.each do |class_name, kind|
        klass = constant(class_name)
        return kind if klass && error.is_a?(klass)
      end
      nil
    end

    # @param error [Exception]
    # @return [Symbol] the kind for an HTTP error's status. A Faraday error
    #   with no status is a network error, and so is an untyped error on a
    #   2xx (a reply RubyLLM can't use); a RubyLLM error with no status is of
    #   unknown cause (:unknown, the composition's error by Outcome's rule)
    def http_kind(error)
      status = status_of(error)
      return (error.class.name.to_s.start_with?("Faraday") ? :network : :unknown) unless status
      return :server if (500..599).cover?(status)
      return :network if (200..299).cover?(status) # an empty body, or not JSON: no model answered
      return :invalid_request if (400..499).cover?(status) && !HTTP_STATUS_KINDS.key?(status)

      HTTP_STATUS_KINDS.fetch(status, :unknown)
    end

    # @return [Integer, nil] the HTTP status a RubyLLM or Faraday error carries
    def status_of(error)
      return error.response_status if error.respond_to?(:response_status) && error.response_status
      return nil unless error.respond_to?(:response) && error.response

      response = error.response
      status = response.is_a?(Hash) ? (response[:status] || response["status"]) : (response.status if response.respond_to?(:status))
      status.is_a?(Integer) ? status : Integer(status.to_s, exception: false)
    end

    def build(kind, error)
      kind = http_kind(error) if kind == :http
      # A "server error" on a 2xx is the provider's answer to this prompt
      # (Cohere's finish reason ERROR), not an outage
      kind = :unknown if kind == :server && (200..299).cover?(status_of(error))
      kind = (error.respond_to?(:timeout?) && error.timeout?) ? :timeout : :network if kind == :connection
      message = error.message.to_s
      context = {source: error.class.name}
      response = response_body(error)

      case kind
      when :authentication
        Errors::LlmAuthenticationError.new(message, response: response, context: context)
      when :rate_limit
        Errors::LlmRateLimitError.new(message, retry_after: retry_after(error), response: response, context: context)
      when :invalid_request
        Errors::LlmInvalidRequestError.new(message, response: response, context: context)
      when :refusal
        Errors::LlmRefusalError.new(message, refusal_category: :harmful_content, response: response, context: context)
      when :server
        Errors::LlmServerError.new(message, response: response, context: context)
      when :timeout
        Errors::LlmTimeoutError.new(message, context: context)
      when :network
        Errors::LlmNetworkError.new(message, network_exception: error, context: context)
      when :tool_round_limit
        Errors::ToolRoundLimitError.new(message, context: context)
      when :truncated
        Errors::LlmTruncatedError.new(message, response: response, context: context)
      when :parse
        Errors::LlmParseError.new(message, parse_exception: error, response: response, context: context)
      when :cancelled
        Errors::LlmCancelledError.new(message, context: context)
      when :unknown
        Errors::LlmError.new(message, response: response, context: context)
      end
    end

    def constant(name)
      Object.const_get(name) if Object.const_defined?(name)
    rescue NameError
      nil
    end

    # RubyLLM errors carry a Faraday::Response; Faraday's own errors carry a
    # Hash with :status, :headers and :body
    def response_body(error)
      return nil unless error.respond_to?(:response) && error.response

      response = error.response
      body = if response.is_a?(Hash)
        response[:body] || response["body"]
      elsif response.respond_to?(:body)
        response.body
      end
      body.is_a?(Hash) ? body : nil
    end

    # Seconds a 429 asks to wait: Retry-After as seconds or an HTTP date
    def retry_after(error)
      headers = response_headers(error)
      value = headers&.[]("retry-after") || headers&.[]("Retry-After")
      return nil unless value

      Integer(value.to_s, exception: false) || [(Time.httpdate(value.to_s) - Time.now).ceil, 0].max
    rescue ArgumentError
      nil
    end

    def response_headers(error)
      return error.response_headers if error.respond_to?(:response_headers)
      return nil unless error.respond_to?(:response)

      error.response.headers if error.response.respond_to?(:headers)
    end
  end
end
