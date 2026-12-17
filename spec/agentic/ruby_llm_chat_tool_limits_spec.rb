# frozen_string_literal: true

require "spec_helper"
require "json"

# A model that keeps asking for a tool never stops on its own. RubyLlmChat
# caps tool rounds per turn by default, and RubyLLM enforces the cap. Real
# RubyLLM chat and tool loop; only the HTTP responses are stubbed.
RSpec.describe Agentic::RubyLlmChat, "tool-loop limits" do
  include WebMock::API

  before(:all) { require "ruby_llm" }
  around { |example| VCR.turned_off { example.run } }
  after { WebMock.reset! }

  let(:lookup_tool) do
    Class.new(RubyLLM::Tool) do
      def self.name = "LookupTool"

      description "Looks up an order"
      parameter :order_id, description: "Order id"

      def execute(order_id:) = "order #{order_id}: still looking"
    end
  end

  let(:context) do
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = "https://llm.example.test/v1"
    end
  end
  let(:messages) { [{role: "user", content: "where is order 7?"}] }
  let(:config) { Agentic::LlmConfig.new(model: "test-model") }
  let(:endpoint) { "https://llm.example.test/v1/responses" }

  def runner(**limits)
    described_class.new(context: context, custom_openai_base: true, tools: [lookup_tool], **limits)
  end

  # Every response asks for the tool again
  before do
    tool_call = {
      id: "resp_loop", object: "response", model: "test-model", status: "completed",
      output: [{type: "function_call", id: "fc_1", call_id: "call_1", name: "lookup",
                arguments: {order_id: "7"}.to_json}],
      usage: {input_tokens: 100, output_tokens: 10, total_tokens: 110}
    }.to_json
    stub_request(:post, endpoint)
      .to_return(status: 200, body: tool_call, headers: {"Content-Type" => "application/json"})
  end

  it "stops a looping model at the round limit with a typed, non-retryable error" do
    expect { runner(tool_rounds: 2).run(messages: messages, config: config) }
      .to raise_error(Agentic::Errors::ToolRoundLimitError) { |e| expect(e.retryable?).to be(false) }
    assert_requested(:post, endpoint, times: 2)
  end

  it "applies the default limits when none are given" do
    expect_any_instance_of(RubyLLM::Chat).to receive(:with_tool_options)
      .with(rounds: 25, calls: 50).and_call_original

    expect { runner.run(messages: messages, config: config) }.to raise_error(Agentic::Errors::ToolRoundLimitError)
    assert_requested(:post, endpoint, times: 25)
  end

  it "takes its limits from the configuration" do
    configuration = Agentic::LegacyConfiguration.new
    configuration.access_token = "test"
    configuration.tools = [lookup_tool]
    configuration.tool_rounds = 3
    configuration.tool_calls = nil

    built = described_class.from_configuration(configuration)

    expect(built.instance_variable_get(:@tool_rounds)).to eq(3)
    expect(built.instance_variable_get(:@tool_calls)).to be_nil
  end

  it "leaves a tool-free chat's options alone" do
    expect_any_instance_of(RubyLLM::Chat).not_to receive(:with_tool_options)
    stub_request(:post, endpoint).to_return(status: 200, headers: {"Content-Type" => "application/json"}, body: {
      id: "resp_1", object: "response", model: "test-model", status: "completed",
      output: [{type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: "hi"}]}],
      usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}
    }.to_json)

    described_class.new(context: context, custom_openai_base: true).run(messages: messages, config: config)
  end

  describe "LegacyConfiguration limits from the environment" do
    around do |ex|
      old = ENV.values_at("AGENTIC_TOOL_ROUNDS", "AGENTIC_TOOL_CALLS")
      ex.run
    ensure
      ENV["AGENTIC_TOOL_ROUNDS"], ENV["AGENTIC_TOOL_CALLS"] = old
    end

    it "defaults to 25 rounds and 50 calls" do
      ENV.delete("AGENTIC_TOOL_ROUNDS")
      ENV.delete("AGENTIC_TOOL_CALLS")
      config = Agentic::LegacyConfiguration.new

      expect([config.tool_rounds, config.tool_calls]).to eq([25, 50])
    end

    it "reads positive integers, and \"off\" removes a limit" do
      ENV["AGENTIC_TOOL_ROUNDS"] = "8"
      ENV["AGENTIC_TOOL_CALLS"] = "OFF"
      config = Agentic::LegacyConfiguration.new

      expect([config.tool_rounds, config.tool_calls]).to eq([8, nil])
    end

    it "rejects anything else" do
      ENV["AGENTIC_TOOL_ROUNDS"] = "0"

      expect { Agentic::LegacyConfiguration.new }
        .to raise_error(Agentic::Errors::ConfigurationError, /AGENTIC_TOOL_ROUNDS must be a positive integer/)
    end
  end
end
