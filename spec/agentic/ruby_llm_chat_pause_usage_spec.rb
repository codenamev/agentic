# frozen_string_literal: true

require "spec_helper"
require "json"

# The request that asks for an approval-gated tool is billed, whether or not
# anyone ever answers. Real RubyLLM chats and pricing; only the HTTP
# responses are stubbed.
RSpec.describe Agentic::RubyLlmChat, "spend around a tool-level pause" do
  include WebMock::API

  before(:all) { require "ruby_llm" }
  around { |example| VCR.turned_off { example.run } }
  after { WebMock.reset! }

  let(:paint_tool) do
    Class.new(RubyLLM::Tool) do
      def self.name = "PaintTool"

      description "Paints the fence"
      parameter :colour, description: "Paint colour"
      requires_approval

      def execute(colour:) = "painted #{colour}"
    end
  end

  let(:context) do
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = "https://llm.example.test/v1"
    end
  end
  let(:runner) { described_class.new(context: context, tools: [paint_tool]) }
  let(:messages) { [{role: "user", content: "paint the fence red"}] }
  let(:model) { "gpt-4o-mini" }
  let(:config) { Agentic::LlmConfig.new(model: model) }

  def response_body(output, input_tokens:, output_tokens:)
    {id: "resp_#{input_tokens}", object: "response", model: model, status: "completed", output: output,
     usage: {input_tokens: input_tokens, output_tokens: output_tokens, total_tokens: input_tokens + output_tokens}}.to_json
  end

  # gpt-4o-mini in RubyLLM's registry: $0.15 in, $0.60 out per million
  def price(input, output)
    (input * 0.15 + output * 0.60) / 1_000_000
  end

  before do
    tool_call = response_body(
      [{type: "function_call", id: "fc_1", call_id: "call_1", name: "paint", arguments: {colour: "red"}.to_json}],
      input_tokens: 100, output_tokens: 10
    )
    answer = response_body(
      [{type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: "The fence is red."}]}],
      input_tokens: 130, output_tokens: 20
    )
    stub_request(:post, "https://llm.example.test/v1/responses")
      .to_return({status: 200, body: tool_call, headers: {"Content-Type" => "application/json"}},
        {status: 200, body: answer, headers: {"Content-Type" => "application/json"}})
  end

  def pause
    runner.run(messages: messages, config: config)
    raise "expected a pause"
  rescue Agentic::Errors::ToolInputRequiredError => e
    e
  end

  it "carries the tokens and cost of the request that asked" do
    error = pause

    expect(error.usage).to eq(prompt_tokens: 100, completion_tokens: 10, total_tokens: 110)
    expect(error.cost).to be_within(1e-12).of(price(100, 10))
  end

  it "doesn't count the pre-pause request again on the resumed turn" do
    error = pause
    saved = {questions: JSON.parse(JSON.generate(error.questions), symbolize_names: true),
             chat_state: JSON.parse(JSON.generate(error.chat_state))}
    resumed = runner.run(messages: messages, config: config, tool_resume: Agentic::ToolAnswers.resolve(saved, "yes"))

    expect(resumed.content).to eq("The fence is red.")
    expect([resumed.input_tokens, resumed.output_tokens]).to eq([130, 20])
    expect(resumed.cost).to be_within(1e-12).of(price(130, 20))
  end

  context "with a model RubyLLM can't price" do
    let(:model) { "test-model" }
    let(:runner) { described_class.new(context: context, custom_openai_base: true, tools: [paint_tool]) }

    it "keeps the tokens and leaves the cost unknown, not zero" do
      error = pause

      expect(error.usage[:total_tokens]).to eq(110)
      expect(error.cost).to be_nil
    end
  end
end
