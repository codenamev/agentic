# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::RubyLlmChat do
  # Records every setter call so specs can assert the translation without
  # touching the network.
  let(:fake_chat_class) do
    Class.new do
      attr_reader :calls, :reply, :chunks
      attr_accessor :error, :tokens

      def initialize(reply, chunks = [])
        @reply = reply
        @chunks = chunks
        @calls = []
      end

      %i[add_message with_temperature with_max_output_tokens with_schema with_provider_options].each do |name|
        define_method(name) do |*args, **kwargs|
          @calls << [name, kwargs.empty? ? args.first : kwargs]
          self
        end
      end

      def complete
        raise error if error
        chunks.each { |c| yield c } if block_given?
        reply
      end
    end
  end

  let(:tokens) { Struct.new(:input, :output).new(12, 5) }
  let(:reply) do
    Struct.new(:content, :model, :finish_reason, :tokens).new("hi there", "gpt-4o-mini", :stop, tokens)
  end
  let(:chat) { fake_chat_class.new(reply) }
  let(:context) { double("RubyLLM::Context", chat: chat) }
  let(:runner) { described_class.new(context: context) }
  let(:config) { Agentic::LlmConfig.new(model: "gpt-4o-mini", temperature: 0.2, max_tokens: 50) }
  let(:messages) { [{role: "system", content: "be terse"}, {"role" => "user", "content" => "hello"}] }

  def run(**overrides, &block)
    runner.run(messages: messages, config: config, **overrides, &block)
  end

  describe "the Responses include workaround" do
    # ruby_llm 2.2.3's Responses payload always asks for
    # include: ["reasoning.encrypted_content"], which OpenAI rejects for
    # non-reasoning models with a 400. agentic keeps the Responses API and
    # empties that one field for them.
    def provider_options_sent
      chat.calls.filter_map { |name, arg| arg if name == :with_provider_options }
    end

    it "keeps RubyLLM's default protocol (Responses) for OpenAI models" do
      run

      expect(context).to have_received(:chat).with(hash_including(model: "gpt-4o-mini", protocol: nil))
    end

    it "empties include for an OpenAI model RubyLLM doesn't mark as reasoning" do
      run

      expect(provider_options_sent).to eq([{include: []}])
    end

    it "leaves include alone for an OpenAI reasoning model" do
      config.model = "gpt-5-nano"

      run

      expect(provider_options_sent).to be_empty
    end

    it "leaves include alone for other providers, unknown models and custom base URLs" do
      config.model = "claude-sonnet-4-5"
      config.provider = :anthropic
      run
      unknown = Agentic::LlmConfig.new(model: "not-a-registered-model", provider: :openai)
      described_class.new(context: context).run(messages: messages, config: unknown)
      described_class.new(context: context, custom_openai_base: true).run(messages: messages, config: Agentic::LlmConfig.new(model: "gpt-4o-mini"))

      expect(provider_options_sent).to be_empty
    end

    it "leaves include alone on Chat Completions, and when the config sets include itself" do
      config.protocol = :chat_completions
      run
      own = Agentic::LlmConfig.new(model: "gpt-4o-mini", additional_options: {include: ["message.output_text.logprobs"]})
      described_class.new(context: context).run(messages: messages, config: own)

      expect(provider_options_sent).to eq([{include: ["message.output_text.logprobs"]}])
    end

    it "lets LlmConfig#protocol choose the protocol" do
      config.protocol = "chat_completions"

      run

      expect(context).to have_received(:chat).with(hash_including(model: "gpt-4o-mini", protocol: :chat_completions))
    end
  end

  describe "choosing the model and provider" do
    it "leaves the provider to RubyLLM's registry when the config names none" do
      run

      expect(context).to have_received(:chat).with(hash_including(model: "gpt-4o-mini", provider: nil, assume_model_exists: false))
    end

    it "uses the config's provider" do
      config.model = "claude-sonnet-4-5"
      config.provider = :anthropic

      run

      expect(context).to have_received(:chat).with(hash_including(model: "claude-sonnet-4-5", provider: :anthropic, assume_model_exists: false))
    end

    it "means :openai and skips the registry behind a custom OpenAI base URL" do
      described_class.new(context: context, custom_openai_base: true).run(messages: messages, config: config)

      expect(context).to have_received(:chat).with(hash_including(model: "gpt-4o-mini", provider: :openai, assume_model_exists: true))
    end

    it "keeps an explicit non-OpenAI provider in the registry behind a custom OpenAI base URL" do
      config.provider = :anthropic

      described_class.new(context: context, custom_openai_base: true).run(messages: messages, config: config)

      expect(context).to have_received(:chat).with(hash_including(model: "gpt-4o-mini", provider: :anthropic, assume_model_exists: false))
    end

    it "skips the registry for local providers such as Ollama" do
      require "ruby_llm"
      config.model = "llama3.2"
      config.provider = :ollama

      run

      expect(context).to have_received(:chat).with(hash_including(model: "llama3.2", provider: :ollama, assume_model_exists: true))
    end
  end

  it "adds every message in order, with symbol roles" do
    run

    added = chat.calls.filter_map { |name, arg| arg if name == :add_message }
    expect(added).to eq([{role: :system, content: "be terse"}, {role: :user, content: "hello"}])
  end

  it "maps temperature and max_tokens onto RubyLLM setters and sends no unset penalties" do
    run

    expect(chat.calls).to include([:with_temperature, 0.2], [:with_max_output_tokens, 50])
    # gpt-4o-mini still gets the Responses include workaround, and nothing else
    sent = chat.calls.filter_map { |name, arg| arg if name == :with_provider_options }
    expect(sent).to eq([{include: []}])
  end

  it "leaves temperature to the model when the config's is nil" do
    config.temperature = nil

    run

    expect(chat.calls.map(&:first)).not_to include(:with_temperature)
  end

  it "passes penalties, top_p and additional options through provider options when set" do
    config.top_p = 0.9
    config.presence_penalty = 0.1
    config.additional_options = {service_tier: "flex"}

    run

    expect(chat.calls).to include([:with_provider_options, {include: [], top_p: 0.9, presence_penalty: 0.1, service_tier: "flex"}])
  end

  it "hands a schema's envelope to with_schema" do
    schema = Agentic::StructuredOutputs::Schema.new("answer") { |s| s.string(:text) }

    run(schema: schema)

    expect(chat.calls).to include([:with_schema, schema.to_hash])
  end

  describe "the returned turn" do
    it "carries the message, model and the chat's usage" do
      turn = run

      expect(turn).to be_a(Agentic::ChatTurn)
      expect(turn.content).to eq("hi there")
      expect(turn.model).to eq("gpt-4o-mini")
      expect([turn.input_tokens, turn.output_tokens]).to eq([12, 5])
      expect(turn.tool_results).to eq([])
      expect(turn).not_to be_denied
    end

    it "reports usage summed over every request the chat made, not just the last" do
      chat.tokens = Struct.new(:input, :output).new(40, 9)

      expect(run.then { |t| [t.input_tokens, t.output_tokens] }).to eq([40, 9])
    end

    it "falls back to the message's usage when the chat recorded none" do
      chat.tokens = Struct.new(:input, :output).new(nil, nil)

      expect(run.then { |t| [t.input_tokens, t.output_tokens] }).to eq([12, 5])
    end

    it "leaves usage unknown when neither the chat nor the message knows it" do
      reply.tokens = nil

      turn = run

      expect(turn).not_to be_usage_reported
      expect(turn.stats).not_to be_usage_reported
    end
  end

  it "streams each non-empty content delta to the block" do
    chunk = Struct.new(:content)
    streaming_chat = fake_chat_class.new(reply, [chunk.new("hi "), chunk.new(nil), chunk.new(""), chunk.new("there")])
    allow(context).to receive(:chat).and_return(streaming_chat)
    seen = []

    run { |text| seen << text }

    expect(seen).to eq(["hi ", "there"])
  end

  context "when RubyLLM raises" do
    before do
      stub_const("RubyLLM::Error", Class.new(StandardError))
      stub_const("RubyLLM::UnauthorizedError", Class.new(RubyLLM::Error))
    end

    it "raises the typed agentic error" do
      chat.error = RubyLLM::UnauthorizedError.new("bad key")

      expect { run }.to raise_error(Agentic::Errors::LlmAuthenticationError, /bad key/)
    end

    it "lets unknown exceptions through unchanged" do
      chat.error = ArgumentError.new("nope")

      expect { run }.to raise_error(ArgumentError, "nope")
    end
  end

  describe ".from_configuration" do
    let(:configuration) do
      Agentic::LegacyConfiguration.new.tap do |c|
        c.access_token = "test"
        c.tools = []
      end
    end

    it "builds on the configuration's private RubyLLM context" do
      built = described_class.from_configuration(configuration)

      expect(built.context.config.openai_api_key).to eq("test")
      expect(built.instance_variable_get(:@custom_openai_base)).to be(false)
    end

    it "flags a custom base URL" do
      configuration.api_base_url = "http://localhost:11434/v1"

      expect(described_class.from_configuration(configuration).instance_variable_get(:@custom_openai_base)).to be(true)
    end
  end

  describe "tools that pause for a person (ADR-023 point 7)" do
    # JournalToolCallState subclasses RubyLLM's state, so these load it
    before(:all) { require "ruby_llm" }

    let(:tool) { Class.new }
    let(:message) { Struct.new(:role, :content).new(:user, "paint it") }
    let(:tool_chat) do
      msg = message
      fake_chat_class.new(reply).tap do |c|
        c.define_singleton_method(:with_tools) { |*tools| (@tools = tools) && self }
        c.define_singleton_method(:tools) { @tools }
        c.define_singleton_method(:with_tool_options) { |**opts| (@tool_options = opts) && self }
        c.define_singleton_method(:tool_options) { @tool_options }
        c.define_singleton_method(:tool_call_state=) { |s| @state = s }
        c.define_singleton_method(:state) { @state }
        c.define_singleton_method(:pending_questions) { @pending || [] }
        c.define_singleton_method(:pending=) { |q| @pending = q }
        c.define_singleton_method(:messages) { [msg] }
        message.define_singleton_method(:to_h) { {role: role, content: content} }
        message.define_singleton_method(:tool_result?) { false }
      end
    end
    let(:tool_context) { double("RubyLLM::Context", chat: tool_chat) }
    let(:tool_runner) { described_class.new(context: tool_context, tools: [tool]) }

    it "registers the tools and swaps in a journal-backed tool-call state" do
      tool_runner.run(messages: messages, config: config)

      expect(tool_chat.tools).to eq([tool])
      expect(tool_chat.state).to be_a(Agentic::JournalToolCallState)
      expect(tool_chat.tool_options).to eq(rounds: 25, calls: 50)
    end

    it "returns the reply when nothing waits on a person" do
      expect(tool_runner.run(messages: messages, config: config).content).to eq("hi there")
    end

    it "raises ToolInputRequiredError with the questions and chat_state when the turn pauses" do
      tool_chat.pending = [RubyLLM::Question.asked(0, "Which colour?", choices: %w[red blue])]

      expect { tool_runner.run(messages: messages, config: config) }.to raise_error(Agentic::Errors::ToolInputRequiredError) { |error|
        expect(error.questions.first).to include("kind" => "input", "message" => "Which colour?", "choices" => %w[red blue])
        expect(error.chat_state["messages"]).to eq([{"role" => "user", "content" => "paint it"}])
        expect(error.chat_state["tool_call_state"]).to include("version" => 1)
        expect(JSON.parse(JSON.generate(error.chat_state))).to eq(error.chat_state)
      }
    end

    it "leaves chats without tools alone" do
      run

      expect(chat).not_to respond_to(:with_tools)
    end
  end
end
