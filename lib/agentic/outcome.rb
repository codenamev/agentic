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
  # * **Failed:** the model answered, and its reply is what failed: cut off,
  #   filtered, a refusal, one that doesn't parse, or tool calls that used up
  #   their rounds ({MODEL_ERRORS}).
  # * **Errored:** every other failed attempt, unknown causes included. The
  #   model gave no usable answer, so there is nothing to judge: a rejected
  #   request (400, 404 for a retired model, 422), an outage, a pause for a
  #   person (ADR-023), a full disk, an exception on the way. It moves no
  #   score, like an unjudged answer, and is counted apart. In a trial it is
  #   missing, never lost, or the other version would win by default; in
  #   ordinary runs, several in a row open the health breaker
  #   (CompositionLedger::Entry#breaker).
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

    # The only error types that are the model's own reply failing. A cause
    # missing here is counted as an error, never as a loss
    MODEL_ERRORS = (%w[Agentic::Errors::LlmRefusalError Agentic::Errors::LlmParseError Agentic::Errors::ToolRoundLimitError] + TRUNCATION_ERRORS).freeze

    module_function

    # Asked where the error is caught, since the journal keeps only a name
    # @param error [Exception]
    # @return [Boolean] whether the model answered, and its reply is what
    #   failed. A provider's content policy rejecting the request is not that
    def model_error?(error)
      return false if error.is_a?(Errors::LlmRefusalError) && error.context[:source] == "RubyLLM::ContentFilterError"

      error.class.ancestors.any? { |ancestor| MODEL_ERRORS.include?(ancestor.name) }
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
    #   journal entry (Symbol keys, as replay gives them). A task_failed line
    #   says whether the model :answered; one that doesn't (an older journal)
    #   is read by its error type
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
      elsif line.fetch(:answered) { MODEL_ERRORS.include?(line[:error_type].to_s) }
        base.merge("passed" => false, "failed" => true, "verdict_source" => "the model's reply")
      else
        base.merge("errored" => true)
      end
    end
  end
end
