# frozen_string_literal: true

require "json"

module Agentic
  # Speaks the same `chat(parameters:)` contract LlmClient uses with
  # ruby-openai, but sends the request through RubyLLM. Takes OpenAI-shaped
  # parameters and returns an OpenAI-shaped response hash, so LlmClient's
  # refusal, parse, and LlmResponse handling stay unchanged when the
  # transport swaps.
  #
  # RubyLLM and Faraday exceptions come back out as agentic's typed errors
  # (via RubyLlmErrorMap), which RetryHandler and the intervention pause
  # already branch on.
  class RubyLlmAdapter
    # Parameters with a dedicated RubyLLM setter. Everything else non-nil
    # rides through `with_provider_options`.
    HANDLED = %i[model messages temperature max_tokens response_format stream].freeze

    # Default limit on tool-asking model responses in one turn. RubyLLM
    # leaves this off; agentic sets one so a model looping on a tool fails
    # the task instead of running up a bill.
    DEFAULT_TOOL_ROUNDS = 25

    # Default limit on tool calls run from one model response. Calls past it
    # get an error telling the model to ask for fewer at a time.
    DEFAULT_TOOL_CALLS = 50

    # Builds an adapter from agentic's runtime configuration: the access
    # token and base URL go into a private RubyLLM context (never the global
    # RubyLLM config), and a custom base URL means a local or proxy endpoint
    # whose model names RubyLLM's registry won't know.
    # @param configuration [LegacyConfiguration]
    # @return [RubyLlmAdapter]
    def self.from_configuration(configuration)
      require "ruby_llm"

      base_url = configuration.api_base_url
      context = RubyLLM.context do |c|
        # Local endpoints ignore the key but RubyLLM requires one
        c.openai_api_key = configuration.access_token || "local"
        c.openai_api_base = base_url if base_url
      end

      new(context: context, provider: :openai, assume_model_exists: !base_url.nil?,
        tools: Array(configuration.respond_to?(:tools) ? configuration.tools : nil),
        tool_rounds: configuration.respond_to?(:tool_rounds) ? configuration.tool_rounds : DEFAULT_TOOL_ROUNDS,
        tool_calls: configuration.respond_to?(:tool_calls) ? configuration.tool_calls : DEFAULT_TOOL_CALLS)
    end

    # @param context [RubyLLM::Context, #chat] where chats are built; a
    #   context keeps per-client keys and base URLs off the global config
    #   (the chat it builds must answer #tokens, which reports the turn's usage)
    # @param provider [Symbol, nil] force a provider (e.g. :ollama, :openai)
    # @param assume_model_exists [Boolean] skip RubyLLM's model registry
    #   lookup, needed for local and custom model names
    # @param tools [Array<RubyLLM::Tool, Class>] tools the chat may call. A
    #   tool declared with requires_approval, or one that calls Tool#ask,
    #   can pause the chat for a person (ADR-023 point 7)
    # @param tool_rounds [Integer, nil] most tool-asking model responses one
    #   turn may run before it fails with Errors::ToolRoundLimitError; nil
    #   removes the limit
    # @param tool_calls [Integer, nil] most tool calls run from one model
    #   response; nil removes the limit
    def initialize(context:, provider: nil, assume_model_exists: false, tools: [],
      tool_rounds: DEFAULT_TOOL_ROUNDS, tool_calls: DEFAULT_TOOL_CALLS)
      @context = context
      @provider = provider
      @assume_model_exists = assume_model_exists
      @tools = Array(tools)
      @tool_rounds = tool_rounds
      @tool_calls = tool_calls
    end

    # @param parameters [Hash] OpenAI chat-completions parameters
    # @param tool_resume [Hash, nil] "answers" and "chat_state" from
    #   ToolAnswers.resolve. When given, the chat is the paused one rebuilt
    #   from chat_state (its messages replace parameters[:messages]), the
    #   answers settle its open questions, and the turn carries on
    # @param tools [Boolean] false leaves this adapter's tools off the chat,
    #   so the turn can neither call one nor pause on one
    # @return [Hash] OpenAI chat-completions response shape, plus
    #   "tool_results" (each tool's output, verbatim) when tools ran and
    #   "tool_denied" when a person denied one of the calls
    # @raise [Errors::LlmError] typed error for any RubyLLM/Faraday failure
    # @raise [Errors::ToolInputRequiredError] when the turn (again) waits on a person
    # @raise [Errors::ToolRoundLimitError] when the turn used up its tool rounds
    # @raise [ArgumentError] for a tool_resume on an adapter with no tools, or with tools off
    def chat(parameters:, tool_resume: nil, tools: true)
      raise ArgumentError, "a tool-level pause can't resume with tools off" if tool_resume && !tools

      params = parameters.transform_keys(&:to_sym)
      resume = resume_hash(tool_resume)
      state = tools ? tool_call_state(resume) : nil
      chat = build_chat(params, state, resume)
      stream = params[:stream]

      message = if stream.respond_to?(:call)
        chat.complete { |chunk| forward_chunk(chunk, stream) }
      else
        chat.complete
      end

      raise_if_waiting_on_person(chat, state, message)
      to_openai_response(message, tool_results(chat), usage: chat_usage(chat, message), cost: chat_cost(chat),
        denied: state&.denials? || false)
    rescue Errors::LlmError, Errors::ToolInputRequiredError, ArgumentError
      raise
    rescue => e
      typed = RubyLlmErrorMap.translate(e)
      raise(typed || e)
    end

    private

    def resume_hash(tool_resume)
      return nil unless tool_resume

      raise ArgumentError, "a tool-level pause can't resume on an adapter with no tools" if @tools.empty?

      tool_resume.to_h { |k, v| [k.to_s, v] }
    end

    def tool_call_state(resume)
      return nil if @tools.empty?
      return JournalToolCallState.new unless resume

      JournalToolCallState.from_h(chat_state_part(resume, "tool_call_state"))
    end

    def chat_state_part(resume, key)
      chat_state = resume["chat_state"] || {}
      chat_state[key] || chat_state[key.to_sym]
    end

    def build_chat(params, state, resume)
      chat = @context.chat(
        model: params[:model],
        provider: @provider,
        assume_model_exists: @assume_model_exists
      )

      if resume
        restore_messages(chat, resume)
      else
        Array(params[:messages]).each do |msg|
          msg = msg.transform_keys(&:to_sym)
          chat.add_message(role: msg[:role].to_sym, content: msg[:content])
        end
      end

      chat.with_temperature(params[:temperature]) unless params[:temperature].nil?
      chat.with_max_output_tokens(params[:max_tokens]) if params[:max_tokens]

      schema = json_schema(params[:response_format])
      chat.with_schema(schema) if schema

      extra = params.except(*HANDLED).compact
      chat.with_provider_options(extra) unless extra.empty?

      attach_tools(chat, state)
      apply_answers(chat, resume) if resume
      chat
    end

    # The paused conversation, tool calls and results included, as
    # Message#to_h wrote it (string keys after the journal's JSON trip).
    def restore_messages(chat, resume)
      messages = Array(chat_state_part(resume, "messages"))
      raise ArgumentError, "tool_resume has no chat_state messages to resume from" if messages.empty?

      messages.each { |msg| chat.add_message(msg.transform_keys(&:to_sym)) }
    end

    # Approvals are already decisions in the restored tool-call state
    # (ToolAnswers records them), so Chat#answer leaves those alone; input
    # answers settle the questions tools asked with Tool#ask.
    def apply_answers(chat, resume)
      (resume["answers"] || {}).each { |id, value| chat.answer(id.to_s, value) }
    end

    # Tools get a journal-backed tool-call state, so a pause can carry it
    # out in the task_awaiting_human event and a resumed run can rebuild it.
    # RubyLLM enforces the round and call limits.
    def attach_tools(chat, state)
      return unless state

      chat.with_tools(*@tools)
      chat.with_tool_options(rounds: @tool_rounds, calls: @tool_calls)
      chat.send(:tool_call_state=, state)
    end

    # A chat whose turn ended on tool calls that wait for an approval or an
    # answer has no final reply yet. Raise so the orchestrator pauses the
    # task instead of parsing a half-finished turn.
    # The pause carries what the chat spent getting here, so a journal can
    # count tokens and dollars a paused (or never-resumed) task already used.
    def raise_if_waiting_on_person(chat, state, message)
      return unless state

      questions = chat.pending_questions
      return if questions.empty?

      raise Errors::ToolInputRequiredError.from_questions(questions, chat_state: chat_state(chat, state),
        usage: chat_usage(chat, message), cost: chat_cost(chat))
    end

    def chat_state(chat, state)
      {
        "messages" => chat.messages.map { |m| JSON.parse(JSON.generate(m.to_h)) },
        "tool_call_state" => state.to_h
      }
    end

    def json_schema(response_format)
      return nil unless response_format.is_a?(Hash)

      format = response_format.transform_keys(&:to_sym)
      (format[:type].to_s == "json_schema") ? format[:json_schema] : nil
    end

    # ruby-openai's stream proc receives (chunk_hash, bytesize)
    def forward_chunk(chunk, stream)
      content = chunk.respond_to?(:content) ? chunk.content : nil
      return if content.nil? || content == ""

      stream.call({"choices" => [{"delta" => {"content" => content}}]}, nil)
    end

    # What each tool returned, in order. The final reply may only
    # paraphrase these, and the chat that holds them is discarded.
    def tool_results(chat)
      return [] if @tools.empty?

      chat.messages.select(&:tool_result?).map { |m| m.content.to_s }
    end

    # Usage for the whole turn. A turn that ran tools made one provider
    # request per round, and the final message's tokens cover only the last
    # one; Chat#tokens sums every request the chat made. Falls back to the
    # message when the chat recorded no counts, so unknown stays nil.
    def chat_usage(chat, message)
      usage(chat.tokens) || usage(message&.tokens)
    end

    # Dollar cost of every request the chat made, priced by RubyLLM from its
    # model registry (or the provider's reported amount). "complete" is false
    # when any request couldn't be priced; "total" then sums only the priced
    # ones, a lower bound, and is nil when none were. Unknown is not free.
    def chat_cost(chat)
      entries = chat.respond_to?(:usage_entries) ? Array(chat.usage_entries) : []
      return nil if entries.empty?

      totals = entries.map { |entry| entry.cost&.total }
      complete = totals.none?(&:nil?)
      priced = totals.compact
      {"total" => (priced.sum if priced.any?), "complete" => complete}
    end

    def to_openai_response(message, tool_results, usage:, cost: nil, denied: false)
      response = {
        "model" => message.model,
        "choices" => [{
          "index" => 0,
          "message" => {"role" => "assistant", "content" => serialize(message.content)},
          "finish_reason" => message.finish_reason&.to_s
        }],
        "usage" => usage
      }
      response["cost"] = cost if cost
      response["tool_results"] = tool_results if tool_results.any?
      response["tool_denied"] = true if denied
      response
    end

    # ruby_llm 2.2.3 keeps Message#content a String (structured data lives on
    # #parsed); guard anyway, since LlmClient JSON-parses the content itself.
    def serialize(content)
      (content.is_a?(Hash) || content.is_a?(Array)) ? JSON.generate(content) : content
    end

    def usage(tokens)
      return nil unless tokens

      input = tokens.input
      output = tokens.output
      return nil if input.nil? && output.nil?

      {
        "prompt_tokens" => input,
        "completion_tokens" => output,
        "total_tokens" => input.to_i + output.to_i
      }.compact
    end
  end
end
