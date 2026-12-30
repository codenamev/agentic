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
  # * **Errored:** only causes outside the composition: an error type on the
  #   allowlist ({ERRORED}: a rate limit (429), a server error (5xx, 529), a
  #   connection failure or timeout, an authentication, payment or
  #   permission error (401, 402, 403) or another pause for a person
  #   (ADR-023), a tool waiting for input, and cancellation), or an error of
  #   the machine or network raised anywhere else, which the journal line
  #   says ("environment", {EnvironmentalCause}). They move no score, like
  #   an unjudged answer, and are counted apart. So does a trial
  #   the model gave no usable reply in ("answered" false, which only the
  #   trial runner writes: Trials::Subject::Attempt#answered?). A version
  #   that never answered wasn't tested, and must not lose, or the other
  #   would win by default. A run of errored attempts opens the health
  #   breaker instead (CompositionLedger::Entry#breaker).
  # * **Failed:** every other error, unknown causes included (fail closed):
  #   a 404 for a retired model, a 409, 413 or 422, a refusal, an
  #   unparseable reply, a used-up tool-round limit, an exception from the
  #   composition's own code, an error with no type.
  # * **Declined:** a person said no to a tool call. Counted, not a run.
  # * **Completed:** a whole answer. It passes or fails only when a verdict
  #   source says so; otherwise it is unjudged.
  module Outcome
    # RubyLLM's normalized finish reason for a reply cut off by the output limit
    TRUNCATION = "max_tokens"

    # RubyLLM's normalized finish reason for a reply a content filter stopped
    CONTENT_FILTER = "content_filter"

    # Error types that mean the task is waiting for a person (ADR-023). Full
    # class names, as for every list here: a class of yours that shares its
    # last name with one of these is not one. The bare names are the
    # ones ADR-023 gives custom agents to pause with.
    PAUSES = %w[Agentic::Errors::LlmAuthenticationError Agentic::Errors::ConfigurationError Agentic::Errors::ToolInputRequiredError
      RubyLLM::ConfigurationError RubyLLM::UnauthorizedError RubyLLM::ForbiddenError RubyLLM::PaymentRequiredError
      AuthenticationError PermissionDeniedError ConfigurationError ToolInputRequiredError].freeze

    # Error types that are truncation
    TRUNCATION_ERRORS = %w[Agentic::Errors::LlmTruncatedError RubyLLM::ToolCallTruncatedError].freeze

    # The only error types that are not the composition's doing: the
    # provider's availability, the account, a person, or the run being
    # stopped
    ERRORED = (%w[Agentic::Errors::LlmRateLimitError Agentic::Errors::LlmServerError Agentic::Errors::LlmTimeoutError
      Agentic::Errors::LlmNetworkError Agentic::Errors::LlmCancelledError RubyLLM::CancelledError Async::Stop Async::Cancel Interrupt] + PAUSES).freeze

    module_function

    # @param error_type [String, nil] an error's class name
    # @param environment [String, nil] what {EnvironmentalCause} said of it
    # @return [Boolean] whether the error is not a judgement of the
    #   composition, so it moves no score
    def errored?(error_type, environment = nil)
      !environment.nil? || ERRORED.include?(error_type.to_s)
    end

    # @param finish_reason [String, Symbol, nil] why the reply ended
    # @param flag [Boolean, nil] an explicit truncated flag, when one was recorded
    # @param error_type [String, nil] the attempt's error, when it had one
    # @return [Boolean] whether the reply stopped at the output limit
    def truncated?(finish_reason, flag = nil, error_type = nil)
      flag == true || finish_reason.to_s == TRUNCATION || TRUNCATION_ERRORS.include?(error_type.to_s)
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
      PAUSES.include?(error_type.to_s)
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
      elsif line[:answered] == false || errored?(line[:error_type], line[:environment])
        base.merge("errored" => true)
      else
        base.merge("passed" => false, "failed" => true, "verdict_source" => "the composition's error")
      end
    end
  end
end
