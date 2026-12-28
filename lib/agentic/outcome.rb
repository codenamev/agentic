# frozen_string_literal: true

module Agentic
  # How an attempt ended (ADR-027 point 1), worked out in one place: the
  # journal writes it, replay and the ledger read it, the orchestrator acts
  # on it, and the trial runner records it the same way.
  #
  # * **Truncated:** the reply stopped at the output limit (RubyLLM's
  #   normalized finish reason "max_tokens", or a tool call cut off by it).
  #   It is not a completed answer and never a pass. Output limits are part
  #   of a composition's identity (its settings), so a truncated reply is
  #   the composition's failure. The orchestrator fails the task, so its
  #   dependents never consume half an answer.
  # * **Refused:** the provider's content filter stopped the reply (finish
  #   reason "content_filter"). The composition's failure.
  # * **Errored:** only causes outside the composition, by allowlist
  #   ({ERRORED}): a rate limit (429), a server error (5xx, 529), a
  #   connection failure or timeout, an authentication, payment or
  #   permission error (401, 402, 403) or another pause for a person
  #   (ADR-023), a tool waiting for input, and cancellation. They move no
  #   score, like an unjudged answer, and are counted apart. A run of them
  #   trips the health breaker instead (CompositionLedger::Entry#breaker).
  # * **Failed:** every other error, unknown causes included (fail closed):
  #   a 404 for a retired model, a 409, 413 or 422, a refusal, an
  #   unparseable reply, a used-up tool-round limit, an exception from the
  #   composition's own code, an error with no type. An environmental error
  #   misfiled this way charges every candidate alike; a real fault becomes
  #   retirable.
  # * **Declined:** a person said no to a tool call. Counted, not a run.
  # * **Completed:** a whole answer. It passes or fails only when a verdict
  #   source says so; otherwise it is unjudged.
  module Outcome
    # RubyLLM's normalized finish reason for a reply cut off by the output limit
    TRUNCATION = "max_tokens"

    # RubyLLM's normalized finish reason for a reply a content filter stopped
    CONTENT_FILTER = "content_filter"

    # Error types that mean the task is waiting for a person (ADR-023),
    # compared by their last segment
    PAUSES = %w[AuthenticationError LlmAuthenticationError PermissionDeniedError ConfigurationError ToolInputRequiredError].freeze

    # Error types that are truncation, compared by their last segment
    TRUNCATION_ERRORS = %w[LlmTruncatedError ToolCallTruncatedError].freeze

    # The only error types that are not the composition's doing, compared by
    # their last segment: the provider's availability, the account, a
    # person, or the run being stopped
    ERRORED = (%w[LlmRateLimitError LlmServerError LlmTimeoutError LlmNetworkError LlmCancelledError
      CancelledError Stop Interrupt] + PAUSES).freeze

    module_function

    # @param error_type [String, nil] an error's class name
    # @return [Boolean] whether the error is one of {ERRORED}: not a
    #   judgement of the composition, so it moves no score
    def errored?(error_type)
      ERRORED.include?(last(error_type))
    end

    # @param error_type [String, nil] an error's class name
    # @return [Boolean] whether the error counts against the composition:
    #   anything not {ERRORED} and not truncation, unknown included
    def composition_error?(error_type)
      !errored?(error_type) && !TRUNCATION_ERRORS.include?(last(error_type))
    end

    # @param finish_reason [String, Symbol, nil] why the reply ended
    # @param flag [Boolean, nil] an explicit truncated flag, when one was recorded
    # @param error_type [String, nil] the attempt's error, when it had one
    # @return [Boolean] whether the reply stopped at the output limit
    def truncated?(finish_reason, flag = nil, error_type = nil)
      flag == true || finish_reason.to_s == TRUNCATION || TRUNCATION_ERRORS.include?(last(error_type))
    end

    # @param finish_reason [String, Symbol, nil]
    # @return [Boolean] whether a "successful" reply is no answer: cut off by
    #   the output limit, or stopped by a content filter
    def unusable?(finish_reason)
      [TRUNCATION, CONTENT_FILTER].include?(finish_reason.to_s)
    end

    # @param error_type [String, nil] an error's class name
    # @return [Boolean] whether the error pauses the task for a person
    def pause?(error_type)
      PAUSES.include?(last(error_type))
    end

    # The fields that say how an attempt ended
    # @param line [Hash] a task_succeeded, task_failed or task_declined
    #   journal entry (Symbol keys, as replay gives them)
    # @param verdict [Hash, nil] {passed:, source:} from a verdict source;
    #   read only for a completed answer
    # @return [Hash{String=>Object}] "completed", "truncated", "declined",
    #   "errored", "passed" (nil when unjudged or not a run), "failed",
    #   "verdict_source", "finish_reason" and "error_type"
    def classify(line, verdict = nil)
      truncated = truncated?(line[:finish_reason], line[:truncated], line[:error_type])
      base = {"completed" => false, "truncated" => truncated, "declined" => false, "errored" => false,
              "passed" => nil, "failed" => false, "finish_reason" => line[:finish_reason]&.to_s, "error_type" => line[:error_type]}
      if line[:event] == "task_declined"
        base.merge("declined" => true)
      elsif truncated
        base.merge("passed" => false, "failed" => true, "verdict_source" => "cut off by the output limit")
      elsif line[:finish_reason].to_s == CONTENT_FILTER
        base.merge("passed" => false, "failed" => true, "verdict_source" => "stopped by a content filter")
      elsif line[:event] == "task_succeeded"
        judged = verdict ? {"passed" => verdict[:passed] == true, "failed" => verdict[:passed] != true, "verdict_source" => verdict[:source]} : {}
        base.merge("completed" => true).merge(judged)
      elsif errored?(line[:error_type])
        base.merge("errored" => true)
      else
        base.merge("passed" => false, "failed" => true, "verdict_source" => "the composition's error")
      end
    end

    # @return [String] a class name's last segment
    def last(error_type)
      error_type.to_s.split("::").last.to_s
    end
  end
end
