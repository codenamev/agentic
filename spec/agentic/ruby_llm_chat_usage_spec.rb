# frozen_string_literal: true

require "spec_helper"
require "json"

# A turn that runs a tool makes two requests: one that asks for the tool, one
# that answers with its result. Both are billed. The reply message carries
# only the second request's usage, so the turn's usage has to come from the
# chat. Real RubyLLM chat and tool loop; only the HTTP responses are stubbed.
RSpec.describe Agentic::RubyLlmChat, "usage across tool rounds" do
  include WebMock::API

  before(:all) { require "ruby_llm" }
  around { |example| VCR.turned_off { example.run } }
  after { WebMock.reset! }

  let(:lookup_tool) do
    Class.new(RubyLLM::Tool) do
      def self.name = "LookupTool"

      description "Looks up an order"
      parameter :order_id, description: "Order id"

      def execute(order_id:) = "order #{order_id}: shipped"
    end
  end

  let(:context) do
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = "https://llm.example.test/v1"
    end
  end
  let(:runner) { described_class.new(context: context, custom_openai_base: true, tools: [lookup_tool]) }
  let(:messages) { [{role: "user", content: "where is order 7?"}] }
  let(:config) { Agentic::LlmConfig.new(model: "test-model") }

  # RubyLLM 2.2's OpenAI provider speaks the Responses API
  def response_body(output, input_tokens:, output_tokens:)
    {
      id: "resp_#{input_tokens}",
      object: "response",
      model: "test-model",
      status: "completed",
      output: output,
      usage: {input_tokens: input_tokens, output_tokens: output_tokens,
              total_tokens: input_tokens + output_tokens}
    }.to_json
  end

  before do
    tool_call = response_body(
      [{type: "function_call", id: "fc_1", call_id: "call_1", name: "lookup",
        arguments: {order_id: "7"}.to_json}],
      input_tokens: 100, output_tokens: 10
    )
    answer = response_body(
      [{type: "message", id: "msg_1", role: "assistant",
        content: [{type: "output_text", text: "Order 7 has shipped."}]}],
      input_tokens: 130, output_tokens: 20
    )

    stub_request(:post, "https://llm.example.test/v1/responses")
      .to_return({status: 200, body: tool_call, headers: {"Content-Type" => "application/json"}},
        {status: 200, body: answer, headers: {"Content-Type" => "application/json"}})
  end

  it "reports both requests' tokens, not only the final reply's" do
    response = runner.run(messages: messages, config: config)

    expect(response.content).to eq("Order 7 has shipped.")
    expect(response.tool_results).to eq(["order 7: shipped"])
    expect([response.input_tokens, response.output_tokens]).to eq([230, 30])
    expect(response.stats.total_tokens).to eq(260)
  end

  it "leaves the cost unknown, not zero, for a model RubyLLM can't price" do
    response = runner.run(messages: messages, config: config)

    expect(response.cost).to be_nil
    expect(response.stats.cost).to be_nil
  end
end

RSpec.describe Agentic::RubyLlmChat, "cost" do
  include WebMock::API

  around { |example| VCR.turned_off { example.run } }
  after { WebMock.reset! }

  it "prices a turn on a model RubyLLM knows" do
    context = RubyLLM.context { |c| c.openai_api_key = "test" }
    runner = described_class.new(context: context)
    body = {
      id: "chatcmpl-1", object: "chat.completion", model: "gpt-4o-mini",
      choices: [{index: 0, message: {role: "assistant", content: "hi"}, finish_reason: "stop"}],
      usage: {prompt_tokens: 1_000_000, completion_tokens: 0, total_tokens: 1_000_000}
    }.to_json
    # gpt-4o-mini is not a reasoning model, so RubyLlmChat uses Chat Completions
    stub_request(:post, "https://api.openai.com/v1/chat/completions")
      .to_return(status: 200, body: body, headers: {"Content-Type" => "application/json"})

    turn = runner.run(messages: [{role: "user", content: "hi"}], config: Agentic::LlmConfig.new(model: "gpt-4o-mini", provider: :openai))

    expect(turn.cost).to be_a(Float).and be > 0
    expect(turn.stats.cost).to eq(turn.cost)
  end
end
