# frozen_string_literal: true

module Agentic
  # Handles retrying operations with configurable backoff strategies.
  #
  # RetryHandler is agentic's one retry layer for LLM calls (ADR-027 point
  # 6): RubyLLM's own retries are off, and an error it gives up on is
  # marked {Errors::LlmError#retries_exhausted!}, so the task failure it
  # becomes is not retryable and PlanOrchestrator doesn't retry it again.
  # By default a persistent 429 or 5xx costs at most 4 HTTP attempts per
  # task, with about 7 s of backoff (1, 2 and 4 s, with 25% jitter), or
  # longer when a rate limit's Retry-After asks for it (capped at 60 s per
  # wait).
  # Authentication, invalid-request, refusal, parse, tool-input and
  # tool-round errors are never retried (ADR-009).
  class RetryHandler
    # @return [Integer] The maximum number of retry attempts
    attr_reader :max_retries

    # @return [Array<Class, String>] List of retryable error types/names
    attr_reader :retryable_errors

    # @return [Symbol] The backoff strategy to use
    attr_reader :backoff_strategy

    # @return [Proc, nil] Optional block to run before each retry
    attr_reader :before_retry

    # @return [Proc, nil] Optional block to run after each retry
    attr_reader :after_retry

    # Initializes a new RetryHandler
    # @param max_retries [Integer] The maximum number of retry attempts
    # @param retryable_errors [Array<Class, String>] Errors to retry: a class
    #   covers its subclasses, a name only the class it names
    # @param backoff_strategy [Symbol] The backoff strategy (:constant, :linear, :exponential)
    # @param backoff_options [Hash] Options for the backoff strategy
    # @param before_retry [Proc, nil] Optional block to run before each retry
    # @param after_retry [Proc, nil] Optional block to run after each retry
    # @option backoff_options [Float] :base_delay The base delay in seconds
    # @option backoff_options [Float] :jitter_factor The jitter factor (0.0-1.0)
    # @option backoff_options [Float] :max_retry_after Longest Retry-After
    #   honoured, in seconds (default 60)
    def initialize(
      max_retries: 3,
      retryable_errors: [Errors::LlmTimeoutError, Errors::LlmRateLimitError, Errors::LlmServerError, Errors::LlmNetworkError],
      backoff_strategy: :exponential,
      backoff_options: {},
      before_retry: nil,
      after_retry: nil
    )
      @max_retries = max_retries
      @retryable_errors = retryable_errors
      @backoff_strategy = backoff_strategy
      @backoff_options = {
        base_delay: 1.0,
        jitter_factor: 0.25,
        max_retry_after: 60.0
      }.merge(backoff_options)
      @before_retry = before_retry
      @after_retry = after_retry
    end

    # Executes the given block with retries
    # @param block [Proc] The block to execute with retries
    # @return [Object] The return value of the block
    # @raise [StandardError] If the block failed after all retries
    def with_retry(&block)
      attempt = 0

      begin
        attempt += 1
        block.call
      rescue Errors::ToolInputRequiredError
        # Waiting on a person, not a failure: never retry or rewrap it
        raise
      rescue => e
        error = e.is_a?(Errors::LlmError) ? e : Errors::LlmError.new(e.message, context: {original_error: e.class.name, environment: EnvironmentalCause.of(e)})

        if retryable?(error, e) && attempt <= max_retries
          delay = wait_for(error, calculate_backoff_delay(attempt))
          Agentic.logger.info("Retry #{attempt}/#{max_retries} for error: #{safe(error)}. Waiting #{delay.round(2)}s before retrying.")

          @before_retry&.call(attempt: attempt, error: error, delay: delay)
          sleep(delay)
          @after_retry&.call(attempt: attempt, error: error, delay: delay)

          retry
        else
          if retryable?(error, e)
            Agentic.logger.error("Max retries (#{max_retries}) exceeded for error: #{safe(error)}")
            # This is the one retry layer: nothing above retries it again
            error.retries_exhausted!
          else
            Agentic.logger.error("Non-retryable error: #{safe(error)}")
          end

          raise error
        end
      end
    end

    private

    # @param error [Errors::LlmError]
    # @return [String] the error's message with secrets removed
    def safe(error)
      error.respond_to?(:safe_message) ? error.safe_message : Security::Config.sanitizer.sanitize_error(error.message)
    end

    # Determines if an error is retryable
    # @param error [Errors::LlmError] The error to check
    # @param raised [StandardError] What the block raised: the same error, or
    #   the one with_retry wrapped, so a direct caller can list a class
    #   outside LlmError (LlmClient types its errors first)
    # @return [Boolean] True if the error is retryable
    def retryable?(error, raised)
      return true if error.respond_to?(:retryable?) && error.retryable?

      raised_name = raised.class.name
      @retryable_errors.any? do |listed|
        if listed.is_a?(Module)
          listed === error || listed === raised
        else
          listed.to_s == raised_name
        end
      end
    end

    # The wait before a retry: the backoff, or the Retry-After a rate limit
    # asked for when that is longer, capped at backoff_options[:max_retry_after]
    # (60 s by default) so a provider can't park a task indefinitely
    # @param error [Errors::LlmError]
    # @param backoff [Float]
    # @return [Float] seconds
    def wait_for(error, backoff)
      asked = error.respond_to?(:retry_after) ? error.retry_after : nil
      return backoff unless asked.is_a?(Numeric) && asked.positive?

      capped = [asked.to_f, @backoff_options[:max_retry_after].to_f].min
      (capped > backoff) ? capped : backoff
    end

    # Calculates the backoff delay for a given attempt
    # @param attempt [Integer] The current attempt number (1-based)
    # @return [Float] The delay in seconds
    def calculate_backoff_delay(attempt)
      base_delay = @backoff_options[:base_delay]

      delay = case @backoff_strategy
      when :constant
        base_delay
      when :linear
        base_delay * attempt
      when :exponential
        base_delay * (2**(attempt - 1))
      else
        base_delay
      end

      if @backoff_options[:jitter_factor] && @backoff_options[:jitter_factor] > 0
        jitter = rand(-delay * @backoff_options[:jitter_factor]..delay * @backoff_options[:jitter_factor])
        delay += jitter
      end

      [delay, 0].max # Ensure positive delay
    end
  end
end
