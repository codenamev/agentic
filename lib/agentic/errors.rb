# frozen_string_literal: true

module Agentic
  # All Agentic error classes live in this one file so that referencing
  # Agentic::Errors (or any constant beneath it) loads every error class.
  # Zeitwerk autoloads a file when its namesake constant is referenced;
  # sibling constants scattered across files would only load alongside
  # their namesakes, making `rescue Errors::LlmTimeoutError` a NameError
  # lottery dependent on load order.
  module Errors
    # Raised when the library is asked to talk to an LLM without usable
    # credentials or endpoint configuration. Raised at client construction
    # time so misconfiguration fails at boot, not at request time.
    class ConfigurationError < StandardError; end

    # Raised by strict-mode journal replay when a line is torn,
    # mis-encoded, or (for task events) missing its identifying keys.
    # Tolerant replay - the recovery default - reports damage on the
    # replayed state instead of raising.
    class JournalDamagedError < StandardError
      # @return [Integer] 1-based line number of the damaged line
      attr_reader :line_number

      # @param message [String] What was wrong
      # @param line_number [Integer] Where it was wrong
      def initialize(message, line_number:)
        @line_number = line_number
        super("#{message} (line #{line_number})")
      end
    end

    # Raised when an agent's chat ends with tool calls waiting on a person:
    # a tool declared with requires_approval, or one that called Tool#ask
    # (ADR-023 point 7). The orchestrator pauses the task instead of failing
    # it, and the journal records #questions and #chat_state in the
    # task_awaiting_human event so another process can answer and resume.
    class ToolInputRequiredError < StandardError
      # @return [Array<Hash>] One JSON-safe hash per pending question
      #   ("id", "kind", "message", and "choices" or "fields" when present)
      attr_reader :questions

      # @return [Hash] The chat's messages and tool-call state as JSON
      attr_reader :chat_state

      # @return [Hash, nil] prompt_tokens:/completion_tokens:/total_tokens:
      #   the turn used before it paused; nil when the provider reported none
      attr_reader :usage

      # @return [Float, nil] USD the turn spent before it paused; nil when
      #   RubyLLM can't price it (never a false zero)
      attr_reader :cost

      # Builds the error from a chat's pending questions.
      # @param questions [Array<RubyLLM::Question>] chat.pending_questions
      # @param chat_state [Hash] What a resumed run needs to rebuild the chat
      # @param usage [Hash, nil] tokens used before the pause
      # @param cost [Float, nil] USD spent before the pause, when known
      # @return [ToolInputRequiredError]
      def self.from_questions(questions, chat_state:, usage: nil, cost: nil)
        new(questions.map { |question| serialize_question(question) }, chat_state: chat_state, usage: usage, cost: cost)
      end

      # A RubyLLM::Question as the journal's JSON shape. A question with a
      # single field that offers choices lists them as "choices"; one with
      # several fields lists them as "fields". An approval has neither.
      # @param question [RubyLLM::Question]
      # @return [Hash]
      def self.serialize_question(question)
        entry = {
          "id" => question.id,
          "kind" => question.approval? ? "approval" : "input",
          "message" => question.message || approval_message(question)
        }
        entry["url"] = question.url if question.url?
        fields = Array(question.fields)
        if fields.size == 1 && fields.first.choices
          entry["choices"] = fields.first.choices
        elsif fields.size > 1
          entry["fields"] = fields.map { |field| field.to_h.transform_keys(&:to_s).compact }
        end
        entry
      end

      def self.approval_message(question)
        call = question.tool_call
        call ? "Allow #{call.name} to run?" : "Allow this tool call to run?"
      end
      private_class_method :approval_message

      # @param questions [Array<Hash>] Serialized questions
      # @param chat_state [Hash] Serialized chat state
      # @param usage [Hash, nil] tokens used before the pause
      # @param cost [Float, nil] USD spent before the pause, when known
      def initialize(questions, chat_state:, usage: nil, cost: nil)
        @questions = questions
        @chat_state = chat_state
        @usage = usage
        @cost = cost
        summary = questions.map { |q| q["message"] }.compact.join("; ")
        super("tool needs input from a person: #{summary}")
      end

      # A pause, not a fault: retrying asks the same questions again.
      # @return [Boolean]
      def retryable?
        false
      end
    end

    # Raised when a person denied a tool call and the task has to stop there.
    # The orchestrator ends the task as :declined, which is final: it is not
    # retried, and resuming from the journal does not ask again.
    class ToolDeniedError < StandardError
      # A person's no, not a fault: retrying would ask them again.
      # @return [Boolean]
      def retryable?
        false
      end
    end

    # Raised when a resume finds another process already holding the
    # journal's claim (<journal>.lock). Two resumers of one journal would
    # both run every pending task and both append to the same file; the
    # second fails fast instead. The OS drops the lock when its holder
    # exits, crashed or not, so there is no stale claim to sweep.
    class JournalBusyError < StandardError
      # @return [String] The journal path that is already claimed
      attr_reader :path

      # @param path [String] The claimed journal
      def initialize(path)
        @path = path
        super("journal #{path} is already being resumed by another process (#{path}.lock is held)")
      end
    end

    # Raised when the composition ledger file can't be read as a ledger
    # (hand-edited into invalid JSON, or another tool's file at its path).
    # The file is left as it is, for a person to fix or `agentic ledger reset`.
    class LedgerDamagedError < StandardError
      # @return [String] The ledger path
      attr_reader :path

      # @param path [String] The ledger file
      # @param reason [String] What is wrong with it
      def initialize(path, reason)
        @path = path
        super("composition ledger #{path} is damaged (#{reason}); fix it or move it aside. " \
          "`agentic ledger reset` erases it, with any evidence it holds")
      end
    end

    # Raised when an authoritative record (ADR-027's outside items: the
    # journal, the ledger, the agent store, a trial's output) would sit
    # inside the agent's workspace, where artifacts it writes could
    # overwrite it (#175)
    class RecordInWorkspaceError < ConfigurationError
      # @return [Hash{String=>String}] record name => its resolved path
      attr_reader :records

      # @return [String] the workspace's resolved path
      attr_reader :workspace

      # @param workspace [String]
      # @param records [Hash{String=>String}]
      def initialize(workspace, records)
        @workspace = workspace
        @records = records
        named = records.map { |name, path| "the #{name} (#{path})" }.join(", ")
        super("#{named} would be inside the workspace #{workspace}, where the agent's artifacts could overwrite it; " \
          "put the workspace somewhere else, or move the record out of it")
      end
    end

    # Raised when a capability's inputs or outputs violate its declared
    # specification. Collects every violation instead of failing on the
    # first, so callers can fix a bad payload in one round trip.
    class ValidationError < StandardError
      # @return [String] The capability whose contract was violated
      attr_reader :capability

      # @return [Symbol] Which side of the contract failed (:inputs or :outputs)
      attr_reader :kind

      # @return [Hash{Symbol=>Array<String>}] Violation messages keyed by attribute
      attr_reader :violations

      # The declared contract for each violated key - type, enum, min/max,
      # required - so callers can render what WOULD have been legal without
      # side-channel knowledge of the contract
      # @return [Hash{Symbol=>Hash}] Declarations keyed by violated attribute
      attr_reader :expectations

      # Structured cross-field rule violations: each carries the rule's
      # identifier, its human message, and the fields it reads - so UIs
      # can highlight the offending inputs, not just print prose
      # @return [Array<Hash>] [{rule:, message:, fields:}, ...]
      attr_reader :rule_violations

      # Typo diagnoses: when a sent key is close to a missing declared
      # key, the error says so - "you sent :weight_kilo - did you mean
      # :weight_kg?". Missing-plus-similar-extra is a typo's signature,
      # and the correction costs one Levenshtein pass at raise time.
      # @return [Array<String>] Human hint sentences (possibly empty)
      attr_reader :hints

      # @param capability [String] The capability name
      # @param kind [Symbol] :inputs or :outputs
      # @param violations [Hash{Symbol=>Array<String>}] Messages keyed by attribute
      # @param expectations [Hash{Symbol=>Hash}] Declarations for violated keys
      # @param rule_violations [Array<Hash>] Structured broken-rule records
      # @param hints [Array<String>] Typo diagnoses to append to the message
      def initialize(capability:, kind:, violations:, expectations: {}, rule_violations: [], hints: [])
        @capability = capability
        @kind = kind
        @violations = violations
        @expectations = expectations
        @rule_violations = rule_violations
        @hints = hints

        details = violations.map { |key, messages| "#{key} #{Array(messages).join(", ")}" }.join("; ")
        details += ". #{hints.join(" ")}" unless hints.empty?
        super("Invalid #{kind} for capability '#{capability}': #{details}")
      end
    end

    # Base class for agent configuration and capability errors
    class AgentError < StandardError; end

    # Raised when a capability is requested that the registry or agent
    # does not know about
    class CapabilityNotFoundError < AgentError
      # @return [String] The capability that could not be found
      attr_reader :capability_name

      # @param capability_name [String] The capability that could not be found
      # @param context [String, nil] Where the lookup failed
      def initialize(capability_name, context: nil)
        @capability_name = capability_name
        message = "Capability not found: #{capability_name}"
        message += " (#{context})" if context
        super(message)
      end
    end

    # Raised when different content is registered under a capability name
    # and version that already exist (ADR-027 point 7). Names and versions
    # are never reused: a changed capability needs a new version, or its
    # predecessor's evidence would carry over to it.
    class CapabilityConflictError < AgentError
      # @param name [String]
      # @param version [String]
      def initialize(name, version)
        super("#{name} v#{version} is already registered with different content; register the change under a new version")
      end
    end

    # Raised when a structured-output schema is requested from an agent
    # whose execution path cannot honor it
    class SchemaNotSupportedError < AgentError; end

    # Raised when an agent is asked to execute but has neither a
    # text_generation capability nor an LLM client configured
    class AgentNotConfiguredError < AgentError
      def initialize(message = nil)
        super(message || "Agent not configured with LLM capabilities. " \
          "Use DefaultAgentProvider or configure llm_client directly.")
      end
    end

    # Raised when the planner cannot break a goal into tasks because the
    # LLM call failed (bad key, network, refusal). An empty plan would
    # otherwise look like success to the caller.
    class PlanningFailedError < StandardError
      # @return [StandardError, nil] The underlying LLM error, if any
      attr_reader :llm_error

      def initialize(message, llm_error: nil)
        super(message)
        @llm_error = llm_error
      end
    end

    # Base class for all LLM-related errors
    class LlmError < StandardError
      include Security::SecureErrorMixin

      # @return [Hash, nil] The raw response from the LLM API, if available
      attr_reader :response

      # @return [Hash, nil] Additional context about the error
      attr_reader :context

      # @param message [String] The error message
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, response: nil, context: nil)
        super(message)
        @response = response
        @context = context || {}
      end

      # Marks the error as one RetryHandler already retried as often as it
      # may (ADR-027 point 6: RetryHandler is the one retry layer). The
      # task failure it becomes is then not retryable, so the orchestrator
      # doesn't retry the same failure again.
      # @return [self]
      def retries_exhausted!
        @retries_exhausted = true
        self
      end

      # @return [Boolean] whether RetryHandler gave up on it
      def retries_exhausted?
        @retries_exhausted == true
      end
    end

    # Error raised when the LLM refuses to respond
    class LlmRefusalError < LlmError
      # @return [String] The refusal message from the LLM
      attr_reader :refusal_message

      # @return [Symbol] The category of refusal
      attr_reader :refusal_category

      # @param refusal_message [String] The refusal message from the LLM
      # @param refusal_category [Symbol, nil] The category of refusal
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(refusal_message, refusal_category: nil, response: nil, context: nil)
        super("LLM refused to respond: #{refusal_message}", response: response, context: context)
        @refusal_message = refusal_message
        @refusal_category = refusal_category || determine_refusal_category(refusal_message)
      end

      # Determines whether this refusal is retryable with modifications
      # @return [Boolean] True if the refusal can be retried with modifications
      def retryable_with_modifications?
        [:unclear_instructions, :needs_clarification, :ambiguous_request, :format_error].include?(@refusal_category)
      end

      private

      # Determines the category of refusal from the message
      # @param message [String] The refusal message
      # @return [Symbol] The category of refusal
      def determine_refusal_category(message)
        message = message.to_s.downcase

        if message.include?("harmful") || message.include?("offensive") || message.include?("illegal")
          :harmful_content
        elsif message.include?("clarif") || message.include?("ambiguous")
          :needs_clarification
        elsif message.include?("format") || message.include?("structure")
          :format_error
        elsif message.include?("unclear") || message.include?("specific")
          :unclear_instructions
        elsif message.include?("capability") || message.include?("unable")
          :capability_limitation
        else
          :general_refusal
        end
      end
    end

    # Error raised when the LLM response cannot be parsed
    class LlmParseError < LlmError
      # @return [Exception] The original parsing exception
      attr_reader :parse_exception

      # @param message [String] The error message
      # @param parse_exception [Exception] The original parsing exception
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, parse_exception: nil, response: nil, context: nil)
        super(message, response: response, context: context)
        @parse_exception = parse_exception
      end
    end

    # Error raised when there's a connection or network issue
    class LlmNetworkError < LlmError
      # @return [Exception] The original network exception
      attr_reader :network_exception

      # @param message [String] The error message
      # @param network_exception [Exception] The original network exception
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, network_exception: nil, context: nil)
        super(message, context: context)
        @network_exception = network_exception
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        true
      end
    end

    # Error raised when the API returns a rate limit error
    class LlmRateLimitError < LlmError
      # @return [Integer, nil] The number of seconds to wait before retrying
      attr_reader :retry_after

      # @param message [String] The error message
      # @param retry_after [Integer, nil] The number of seconds to wait before retrying
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, retry_after: nil, response: nil, context: nil)
        super(message, response: response, context: context)
        @retry_after = retry_after
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        true
      end
    end

    # Error raised when the API returns an authentication error
    class LlmAuthenticationError < LlmError
      # @param message [String] The error message
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, response: nil, context: nil)
        super
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        false
      end
    end

    # Error raised when the API returns a server error
    class LlmServerError < LlmError
      # @param message [String] The error message
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, response: nil, context: nil)
        super
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        true
      end
    end

    # Error raised when the request to the LLM times out
    class LlmTimeoutError < LlmError
      # @param message [String] The error message
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, context: nil)
        super
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        true
      end
    end

    # Raised when a reply stopped at the output limit: a tool call cut off
    # mid-arguments (RubyLLM::ToolCallTruncatedError), or a reply the
    # orchestrator won't pass on as a completed task. Truncation, never
    # retried: a retry pays for the same full-length generation again
    class LlmTruncatedError < LlmError
      # @return [Boolean]
      def retryable?
        false
      end
    end

    # Raised when a chat's generation was cancelled (RubyLLM::CancelledError).
    # No answer, so never a failure of the composition (Outcome)
    class LlmCancelledError < LlmError
      # @return [Boolean]
      def retryable?
        false
      end
    end

    # Error raised when an invalid request is made to the LLM API
    class LlmInvalidRequestError < LlmError
      # @param message [String] The error message
      # @param response [Hash, nil] The raw response from the LLM API
      # @param context [Hash, nil] Additional context about the error
      def initialize(message, response: nil, context: nil)
        super
      end

      # @return [Boolean] Whether this error is retryable
      def retryable?
        false
      end
    end

    # Raised when a task's chat used up its tool rounds (RubyLLM's
    # ToolRoundLimitError, see LegacyConfiguration#tool_rounds). Every tool
    # call that ran has its result, but the model never gave a final reply.
    class ToolRoundLimitError < LlmError
      # A retry would replay the rounds that were already paid for and hit
      # the same limit.
      # @return [Boolean]
      def retryable?
        false
      end
    end

    # Raised when the trial runner won't start a trial run (ADR-026): a
    # suite or matrix that doesn't parse, a design too small to detect the
    # declared effect, conditions that send the model identical requests,
    # or a live run without a budget.
    class TrialRefusedError < StandardError
      # @return [Array<String>] every reason the run was refused
      attr_reader :reasons

      # @param reasons [Array<String>, String] why the run was refused
      def initialize(reasons)
        @reasons = Array(reasons)
        super("Trial refused: #{@reasons.join("; ")}")
      end
    end
  end
end
