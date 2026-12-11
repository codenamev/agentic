# frozen_string_literal: true

require "spec_helper"
require "json"

# A turn that runs a tool makes two requests: one that asks for the tool, one
# that answers with its result. Both are billed. The reply message carries
# only the second request's usage, so the turn's usage has to come from the
# chat. Real RubyLLM chat and tool loop; only the HTTP responses are stubbed.
RSpec.describe Agentic::RubyLlmAdapter, "usage across tool rounds" do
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
  let(:adapter) { described_class.new(context: context, provider: :openai, assume_model_exists: true, tools: [lookup_tool]) }
  let(:parameters) { {model: "test-model", messages: [{role: "user", content: "where is order 7?"}]} }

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
    response = adapter.chat(parameters: parameters)

    expect(response.dig("choices", 0, "message", "content")).to eq("Order 7 has shipped.")
    expect(response["tool_results"]).to eq(["order 7: shipped"])
    expect(response["usage"]).to eq("prompt_tokens" => 230, "completion_tokens" => 30, "total_tokens" => 260)
  end
end
