# frozen_string_literal: true

module Agentic
  # How an attempt ended (ADR-027 point 1), worked out in one place: the
  # journal writes it, replay and the ledger read it, and the trial runner
  # records it the same way.
  #
  # * **Truncated:** the reply stopped at the output limit (RubyLLM's
  #   normalized finish reason "max_tokens"). It is not a completed answer
  #   and never a pass. Output limits are part of a composition's identity
  #   (its settings), so a truncated reply is the composition's failure.
  # * **The composition's error:** the provider refused what the
  #   composition sent (an invalid request, such as a model that can't take
  #   it), the model refused, its reply couldn't be parsed, or it used up
  #   its tool rounds ({COMPOSITION_ERRORS}). A failure, like truncation.
  # * **Errored:** any other error, with no answer: a rate limit, a server
  #   error, a timeout, a network or authentication error, a pause for a
  #   person (ADR-023), or an error of unknown cause. Those are facts about
  #   the provider, the account or the run, not a judgement of the answer,
  #   so they move no score, like an unjudged answer, and are counted apart.
  # * **Declined:** a person said no to a tool call. Counted, not a run.
  # * **Completed:** a whole answer. It passes or fails only when a verdict
  #   source says so; otherwise it is unjudged.
  module Outcome
    # RubyLLM's normalized finish reason for a reply cut off by the output limit
    TRUNCATION = "max_tokens"

    # Error types that mean the task is waiting for a person (ADR-023),
    # compared by their last segment
    PAUSES = %w[AuthenticationError LlmAuthenticationError PermissionDeniedError ConfigurationError ToolInputRequiredError].freeze

    # Error types that are the composition's doing, compared by their last segment
    COMPOSITION_ERRORS = %w[LlmInvalidRequestError LlmRefusalError LlmParseError ToolRoundLimitError].freeze

    module_function

    # @param error_type [String, nil] an error's class name
    # @return [Boolean] whether the error is the composition's failure
    #   (see {COMPOSITION_ERRORS}), not the provider's or the run's
    def composition_error?(error_type)
      COMPOSITION_ERRORS.include?(error_type.to_s.split("::").last)
    end

    # @param finish_reason [String, Symbol, nil] why the reply ended
    # @param flag [Boolean, nil] an explicit truncated flag, when one was recorded
    # @return [Boolean] whether the reply stopped at the output limit
    def truncated?(finish_reason, flag = nil)
      flag == true || finish_reason.to_s == TRUNCATION
    end

    # @param error_type [String, nil] an error's class name
    # @return [Boolean] whether the error pauses the task for a person
    def pause?(error_type)
      PAUSES.include?(error_type.to_s.split("::").last)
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
      truncated = truncated?(line[:finish_reason], line[:truncated])
      base = {"completed" => false, "truncated" => truncated, "declined" => false, "errored" => false,
              "passed" => nil, "failed" => false, "finish_reason" => line[:finish_reason]&.to_s, "error_type" => line[:error_type]}
      if line[:event] == "task_declined"
        base.merge("declined" => true)
      elsif truncated
        base.merge("passed" => false, "failed" => true, "verdict_source" => "cut off by the output limit")
      elsif line[:event] == "task_succeeded"
        judged = verdict ? {"passed" => verdict[:passed] == true, "failed" => verdict[:passed] != true, "verdict_source" => verdict[:source]} : {}
        base.merge("completed" => true).merge(judged)
      elsif composition_error?(line[:error_type])
        base.merge("passed" => false, "failed" => true, "verdict_source" => "the composition's error")
      else
        base.merge("errored" => true)
      end
    end
  end
end
