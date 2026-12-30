# frozen_string_literal: true

require "time" # Time#iso8601/Time.parse - require what you use

module Agentic
  # Represents a failure that occurred during task execution
  # @attr_reader [String] message The failure message
  # @attr_reader [String] type The type of failure
  # @attr_reader [Time] timestamp When the failure occurred
  # @attr_reader [Hash] context Additional context about the failure
  class TaskFailure
    attr_reader :message, :type, :timestamp, :context

    # @return [Boolean, nil] Whether the originating error declared itself
    #   retryable (nil when the error expressed no opinion)
    attr_reader :retryable

    # @return [Hash, nil] {questions:, chat_state:} when a tool inside the
    #   agent's chat paused for a person (Errors::ToolInputRequiredError).
    #   Kept out of context so the PII sanitizer can't rewrite the chat
    #   state a resumed run has to rebuild; the journal holds it in plain
    #   text, like task outputs (ADR-023, Negative).
    attr_reader :pause

    # @return [String, nil] The model the failing agent ran on, when known
    #   (the provider's answer, else the agent's configured model)
    attr_reader :model

    # @return [Float, nil] USD the failed attempt spent, when RubyLLM could
    #   price it; nil when unknown (never a false zero)
    attr_reader :cost

    # @return [String, nil] "timeout", "network" or "machine" when the error
    #   came from there ({EnvironmentalCause}), not from the composition
    attr_reader :environment

    # Initializes a new task failure
    # @param message [String] The failure message
    # @param type [String] The type of failure
    # @param context [Hash] Additional context about the failure
    # @param retryable [Boolean, nil] The originating error's own retryability verdict
    # @param pause [Hash, nil] {questions:, chat_state:} of a tool-level pause
    # @param model [String, nil] The model the agent ran on, when known
    # @param cost [Float, nil] USD the attempt spent, when known
    # @param environment [String, nil] see {#environment}
    # @return [TaskFailure] A new task failure instance
    def initialize(message:, type:, context: {}, retryable: nil, pause: nil, model: nil, cost: nil, environment: nil)
      @message = sanitize_message(message)
      @type = type
      @timestamp = Time.now
      @context = sanitize_context(context)
      @retryable = retryable
      @pause = pause
      @model = model
      @cost = cost
      @environment = environment
    end

    # Whether the originating error declared itself retryable
    # @return [Boolean, nil] nil when the error expressed no opinion
    def retryable?
      @retryable
    end

    # The nil convention: only an EXPLICIT false verdict is hopeless.
    # An error that expressed no opinion (nil) gets suspicion, not a
    # death sentence - breakers should count strikes against it, not
    # trip instantly. These two predicates split the three-valued
    # verdict at the joint policy code actually cares about.
    # @return [Boolean] True when the error testified retrying can never help
    def hopeless?
      @retryable == false
    end

    # @return [Boolean] True when retrying might help (verdict true or no opinion)
    def possibly_transient?
      !hopeless?
    end

    # @return [Boolean] True when a person denied one of the task's tool calls
    def declined?
      @type == "Agentic::Errors::ToolDeniedError"
    end

    # Returns a serializable representation of the failure
    # @return [Hash] The failure as a hash
    def to_h
      {
        message: @message,
        type: @type,
        timestamp: @timestamp.iso8601,
        context: @context,
        retryable: @retryable
      }
    end

    # Creates a task failure from an exception, preserving the exception's
    # own retryability verdict when it offers one (e.g. Errors::LlmRateLimitError)
    # @param exception [Exception] The exception
    # @param context [Hash] Additional context about the failure
    # @param model [String, nil] The model the agent ran on, when known
    # @param cost [Float, nil] USD the attempt spent, when known
    # @return [TaskFailure] A new task failure instance
    def self.from_exception(exception, context = {}, model: nil, cost: nil)
      # Sanitize backtrace based on security configuration
      safe_backtrace = if Security::Config.backtrace_sanitization_enabled? && exception.backtrace
        Security::Config.sanitizer.sanitize(exception.backtrace.first(10), context: :backtrace)
      else
        exception.backtrace&.first(10)
      end

      new(
        message: exception.message,
        type: exception.class.name,
        retryable: retryable_from(exception),
        pause: pause_from(exception),
        model: model,
        cost: cost || (exception.cost if exception.is_a?(Errors::ToolInputRequiredError)),
        environment: EnvironmentalCause.of(exception),
        context: context.merge(
          backtrace: safe_backtrace
        )
      )
    end

    # @param exception [Exception]
    # @return [Boolean, nil] the exception's own verdict; false once
    #   RetryHandler, the one retry layer, already retried it (ADR-027 point 6)
    def self.retryable_from(exception)
      return false if exception.respond_to?(:retries_exhausted?) && exception.retries_exhausted?

      exception.respond_to?(:retryable?) ? exception.retryable? : nil
    end
    private_class_method :retryable_from

    # @param exception [Exception]
    # @return [Hash, nil] The tool-level pause the exception carries
    def self.pause_from(exception)
      return unless exception.is_a?(Errors::ToolInputRequiredError)

      {questions: exception.questions, chat_state: exception.chat_state, usage: exception.usage}.compact
    end
    private_class_method :pause_from

    # Creates a task failure from a hash
    # @param hash [Hash] The hash representation of a task failure
    # @return [TaskFailure] A new task failure instance
    def self.from_hash(hash)
      # Handle the case where hash is not actually a hash
      return new(message: "Unknown error", type: "UnknownError") unless hash.is_a?(Hash)

      # Convert string keys to symbols if necessary
      hash = hash.transform_keys(&:to_sym) if hash.keys.first.is_a?(String)

      new(
        message: hash[:message] || "Unknown error",
        type: hash[:type] || "UnknownError",
        context: hash[:context] || {}
      )
    end

    # Get sanitized failure for logging purposes
    # @return [Hash] Sanitized failure data suitable for logging
    def to_secure_hash
      {
        message: @message, # Already sanitized during initialization
        type: @type,
        timestamp: @timestamp.iso8601,
        context: @context # Already sanitized during initialization
      }
    end

    private

    # Sanitize message content to remove PII
    # @param message [String] The original message
    # @return [String] Sanitized message
    def sanitize_message(message)
      return message unless Security::Config.pii_detection_enabled?
      return "" if message.nil?

      Security::Config.sanitizer.sanitize_error(message)
    end

    # Sanitize context data to remove sensitive information
    # @param context [Hash] The original context
    # @return [Hash] Sanitized context
    def sanitize_context(context)
      return context unless Security::Config.pii_detection_enabled?
      return {} if context.nil?

      sanitized = Security::Config.sanitizer.sanitize(context, context: :error)
      # The sanitizer stringifies keys; restore symbol access expected by callers
      sanitized.transform_keys(&:to_sym)
    end
  end
end
