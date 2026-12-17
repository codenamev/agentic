# frozen_string_literal: true

require "spec_helper"
require "json"

# A turn that pauses on a tool needing approval has already made (and been
# billed for) the request that asked for the tool. The pause has to carry
# that spend, or a task that's never resumed looks free. Real RubyLLM chat
# and tool loop; only the HTTP response is stubbed.
RSpec.describe Agentic::RubyLlmAdapter, "usage spent before a tool-level pause" do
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
  let(:adapter) { described_class.new(context: context, provider: :openai, assume_model_exists: true, tools: [paint_tool]) }
  let(:parameters) { {model: "test-model", messages: [{role: "user", content: "paint the fence red"}]} }

  before do
    tool_call = {
      id: "resp_1", object: "response", model: "test-model", status: "completed",
      output: [{type: "function_call", id: "fc_1", call_id: "call_1", name: "paint",
                arguments: {colour: "red"}.to_json}],
      usage: {input_tokens: 100, output_tokens: 10, total_tokens: 110}
    }.to_json

    stub_request(:post, "https://llm.example.test/v1/responses")
      .to_return(status: 200, body: tool_call, headers: {"Content-Type" => "application/json"})
  end

  def pause_error
    adapter.chat(parameters: parameters)
    raise "expected the turn to pause"
  rescue Agentic::Errors::ToolInputRequiredError => e
    e
  end

  it "carries the tokens of the request that asked for the tool" do
    error = pause_error

    expect(error.questions.map { |q| q["kind"] }).to eq(["approval"])
    expect(error.usage).to eq("prompt_tokens" => 100, "completion_tokens" => 10, "total_tokens" => 110)
  end

  it "carries an unknown, incomplete cost when the model has no registry pricing" do
    expect(pause_error.cost).to eq("total" => nil, "complete" => false)
  end

  it "hands the spend to the TaskFailure's pause" do
    pause = Agentic::TaskFailure.from_exception(pause_error).pause

    expect(pause[:usage]).to include("total_tokens" => 110)
    expect(pause[:cost]).to eq("total" => nil, "complete" => false)
  end
end
