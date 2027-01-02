# frozen_string_literal: true

require "json"

module Agentic
  # Runs one chat turn on RubyLLM: builds a RubyLLM::Chat from agentic's
  # inputs (messages, an LlmConfig, an optional output schema, tools, and a
  # paused chat to resume), completes it, and returns a ChatTurn.
  #
  # The provider comes from the LlmConfig, so any provider RubyLLM supports
  # works; credentials come from the RubyLLM context (see
  # LegacyConfiguration#ruby_llm_context).
  #
  # RubyLLM and Faraday exceptions come back out as agentic's typed errors
  # (via RubyLlmErrorMap), which RetryHandler and the intervention pause
  # already branch on.
  class RubyLlmChat
    # Default limit on tool-asking model responses in one turn. RubyLLM
    # leaves this off; agentic sets one so a model looping on a tool fails
    # the task instead of running up a bill.
    DEFAULT_TOOL_ROUNDS = 25

    # Default limit on tool calls run from one model response. Calls past it
    # get an error telling the model to ask for fewer at a time.
    DEFAULT_TOOL_CALLS = 50

    # Builds a runner from agentic's runtime configuration.
    # @param configuration [LegacyConfiguration]
    # @param overrides [Hash] keyword arguments for {#initialize} that replace
    #   the configuration's (tools:, on_request:, ...); none by default
    # @return [RubyLlmChat]
    def self.from_configuration(configuration, **overrides)
      defaults = {
        custom_openai_base: !configuration.api_base_url.nil?,
        tools: Array(configuration.tools),
        tool_rounds: configuration.tool_rounds,
        tool_calls: configuration.tool_calls
      }
      defaults[:context] = configuration.ruby_llm_context unless overrides.key?(:context)
      new(**defaults.merge(overrides))
    end

    # @return [RubyLLM::Context, #chat] where chats are built
    attr_reader :context

    # @param context [RubyLLM::Context, #chat] where chats are built; a
    #   context keeps agentic's keys and base URLs off the global config (the
    #   chat it builds must answer #tokens, which reports the turn's usage)
    # @param custom_openai_base [Boolean] whether the OpenAI provider points
    #   at a custom (OpenAI-compatible or local) base URL. Then a config with
    #   no provider means :openai, and OpenAI model names skip RubyLLM's
    #   registry, which won't know them
    # @param tools [Array<RubyLLM::Tool, Class>] tools the chat may call. A
    #   tool declared with requires_approval, or one that calls Tool#ask,
    #   can pause the chat for a person (ADR-023 point 7)
    # @param tool_rounds [Integer, nil] most tool-asking model responses one
    #   turn may run before it fails with Errors::ToolRoundLimitError; nil
    #   removes the limit
    # @param tool_calls [Integer, nil] most tool calls run from one model
    #   response; nil removes the limit
    # @param on_request [#call, nil] opt-in observer, called with the fully
    #   rendered provider payload (a copy) and a Hash of :provider, :host and
    #   :protocol before every request the chat sends, tool rounds and
    #   retries included. Off (nil) by default. Trials use it to hash what
    #   the model saw (ADR-026, #160)
    def initialize(context:, custom_openai_base: false, tools: [],
      tool_rounds: DEFAULT_TOOL_ROUNDS, tool_calls: DEFAULT_TOOL_CALLS, on_request: nil)
      @context = context
      @custom_openai_base = custom_openai_base
      @tools = Array(tools)
      @tool_rounds = tool_rounds
      @tool_calls = tool_calls
      @on_request = on_request
    end

    # Runs one turn.
    # @param messages [Array<Hash>] role/content hashes (symbol or string keys)
    # @param config [LlmConfig] model, provider and sampling settings
    # @param schema [StructuredOutputs::Schema, Hash, nil] structured output
    #   schema; anything RubyLLM's Chat#with_schema accepts
    # @param tool_resume [Hash, nil] "answers" and "chat_state" from
    #   ToolAnswers.resolve. When given, the chat is the paused one rebuilt
    #   from chat_state (its messages replace `messages`), the answers settle
    #   its open questions, and the turn carries on
    # @param tools [Boolean] false leaves this runner's tools off the chat,
    #   so the turn can neither call one nor pause on one
    # @yieldparam text [String] each non-empty streamed content delta; when
    #   a block is given the request streams
    # @return [ChatTurn]
    # @raise [Errors::LlmError] typed error for any RubyLLM/Faraday failure
    # @raise [Errors::ToolInputRequiredError] when the turn (again) waits on a person
    # @raise [Errors::ToolRoundLimitError] when the turn used up its tool rounds
    # @raise [ArgumentError] for a tool_resume on a runner with no tools, or with tools off
    def run(messages:, config:, schema: nil, tool_resume: nil, tools: true, &on_text)
      raise ArgumentError, "a tool-level pause can't resume with tools off" if tool_resume && !tools

      resume = resume_hash(tool_resume)
      state = tools ? tool_call_state(resume) : nil
      chat = build_chat(messages, config, schema, state, resume)

      message = if on_text
        chat.complete { |chunk| forward_chunk(chunk, on_text) }
      else
        chat.complete
      end

      raise_if_waiting_on_person(chat, state, message)
      turn(chat, message, denied: state&.denials? || false)
    rescue Errors::LlmError, Errors::ToolInputRequiredError, ArgumentError
      raise
    rescue => e
      typed = RubyLlmErrorMap.translate(e)
      raise(typed || e)
    end

    private

    def resume_hash(tool_resume)
      return nil unless tool_resume

      raise ArgumentError, "a tool-level pause can't resume on a runner with no tools" if @tools.empty?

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

    def build_chat(messages, config, schema, state, resume)
      provider = provider_for(config)
      chat = @context.chat(
        model: config.model,
        provider: provider,
        protocol: protocol_for(config),
        assume_model_exists: assume_model_exists?(provider)
      )

      if resume
        restore_messages(chat, resume)
      else
        add_messages(chat, messages)
      end

      apply_settings(chat, config, schema, provider)
      attach_tools(chat, state)
      apply_answers(chat, resume) if resume
      observe_requests(chat, config)
      chat
    end

    # Hands every rendered payload to the on_request observer, with where
    # it goes. A no-op without one.
    def observe_requests(chat, config)
      return unless @on_request

      info = request_info(chat, config)
      chat.before_request { |payload| @on_request.call(payload, info) }
    end

    def request_info(chat, config)
      provider = chat.provider
      host = begin
        provider.api_base
      rescue NotImplementedError
        nil
      end
      {provider: provider.slug.to_s, host: host, protocol: config.protocol&.to_s}
    end

    # A config naming no provider leaves the choice to RubyLLM's registry,
    # except behind a custom base URL, which is an OpenAI-compatible endpoint
    def provider_for(config)
      config.provider || (@custom_openai_base ? :openai : nil)
    end

    # The wire protocol for the chat: LlmConfig#protocol, or nil for
    # RubyLLM's default (Responses, for OpenAI)
    # @param config [LlmConfig]
    # @return [Symbol, nil]
    def protocol_for(config)
      config.protocol
    end

    # Whether to drop the Responses `include` field RubyLLM always sends.
    # ruby_llm 2.2.3's Responses payload always asks for
    # include: ["reasoning.encrypted_content"], and OpenAI rejects that for
    # models that don't reason (gpt-4o, gpt-4o-mini, gpt-4.1...) with a 400,
    # "Encrypted content is not supported with this model". The Responses API
    # itself works for them, so only the field goes. Applies to OpenAI models
    # RubyLLM's registry knows and doesn't mark as reasoning models, on the
    # Responses protocol; not behind a custom base URL, and never when the
    # config sets `include` itself. ruby_llm 2.3.0 fixed it upstream
    # (https://github.com/crmne/ruby_llm/issues/2078): remove this when the
    # gemspec requires 2.3.
    # @param config [LlmConfig]
    # @param provider [Symbol, nil] the provider the chat is built with
    # @return [Boolean]
    def drop_reasoning_include?(config, provider)
      return false if @custom_openai_base
      return false unless config.protocol.nil? || config.protocol == :responses

      info = registry_model(config.model, provider)
      !info.nil? && info.provider.to_s == "openai" && !info.supports?(:reasoning)
    end

    # @return [RubyLLM::Model::Info, nil] the registry entry, or nil when
    #   RubyLLM doesn't know the model
    def registry_model(model, provider)
      RubyLLM.models.find(model, provider: provider)
    rescue RubyLLM::ModelNotFoundError
      nil
    end

    # Model names behind a custom OpenAI base URL, or on a local provider
    # (Ollama, GPUStack), are not in RubyLLM's registry
    def assume_model_exists?(provider)
      return false unless provider
      return true if provider == :openai && @custom_openai_base

      local_provider?(provider)
    end

    def local_provider?(provider)
      return false unless defined?(RubyLLM::Provider)

      klass = RubyLLM::Provider.providers[provider]
      klass.respond_to?(:local?) && klass.local?
    end

    def add_messages(chat, messages)
      Array(messages).each do |msg|
        msg = msg.transform_keys(&:to_sym)
        chat.add_message(role: msg[:role].to_sym, content: msg[:content])
      end
    end

    def apply_settings(chat, config, schema, provider)
      chat.with_temperature(config.temperature) unless config.temperature.nil?
      chat.with_max_output_tokens(config.max_tokens) if config.max_tokens
      chat.with_schema(schema_payload(schema)) if schema

      extra = config.provider_options
      extra = {include: []}.merge(extra) if drop_reasoning_include?(config, provider)
      chat.with_provider_options(extra) unless extra.empty?
    end

    # StructuredOutputs::Schema#to_hash is a {name:, description:, schema:}
    # envelope, which Chat#with_schema unwraps (strict included)
    def schema_payload(schema)
      schema.respond_to?(:to_hash) ? schema.to_hash : schema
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
    # task instead of parsing a half-finished turn. The requests made so far
    # were billed, so the error carries what they used and cost.
    def raise_if_waiting_on_person(chat, state, message)
      return unless state

      questions = chat.pending_questions
      return if questions.empty?

      raise Errors::ToolInputRequiredError.from_questions(questions, chat_state: chat_state(chat, state),
        usage: pause_usage(chat, message), cost: turn_cost(chat))
    end

    def chat_state(chat, state)
      {
        "messages" => chat.messages.map { |m| JSON.parse(JSON.generate(m.to_h)) },
        "tool_call_state" => state.to_h
      }
    end

    def forward_chunk(chunk, on_text)
      content = chunk.respond_to?(:content) ? chunk.content : nil
      return if content.nil? || content == ""

      on_text.call(content)
    end

    # Usage for the whole turn. A turn that ran tools made one provider
    # request per round, and the final message's tokens cover only the last
    # one; Chat#tokens sums every request the chat made. Falls back to the
    # message when the chat recorded no counts, so unknown stays nil.
    def turn(chat, message, denied:)
      input, output = turn_tokens(chat, message)

      ChatTurn.new(message: message, tool_results: tool_results(chat),
        input_tokens: input, output_tokens: output, denied: denied, cost: turn_cost(chat))
    end

    def turn_tokens(chat, message)
      input, output = token_counts(chat.tokens)
      (input.nil? && output.nil?) ? token_counts(message&.tokens) : [input, output]
    end

    # @return [Hash, nil] token counts under the journal's field names; nil
    #   when the provider reported none
    def pause_usage(chat, message)
      input, output = turn_tokens(chat, message)
      return nil if input.nil? && output.nil?

      {prompt_tokens: input.to_i, completion_tokens: output.to_i, total_tokens: input.to_i + output.to_i}
    end

    # What the turn cost in USD, from RubyLLM's pricing registry. nil when
    # RubyLLM can't price the model (a local or unlisted one) or a request
    # reported no usage: unknown is not free.
    # @return [Float, nil]
    def turn_cost(chat)
      return nil unless chat.respond_to?(:cost)

      total = chat.cost&.total
      total&.to_f
    rescue => e
      Agentic.logger.debug("Could not price the turn: #{e.message}")
      nil
    end

    def token_counts(tokens)
      tokens ? [tokens.input, tokens.output] : [nil, nil]
    end

    # What each tool returned, in order. The final reply may only
    # paraphrase these, and the chat that holds them is discarded.
    def tool_results(chat)
      return [] if @tools.empty?

      chat.messages.select(&:tool_result?).map { |m| m.content.to_s }
    end
  end
end
