# frozen_string_literal: true

require "spec_helper"
require "json"

# The opt-in on_request observer trials use to hash what the model saw.
# Real RubyLLM chat; only the HTTP response is stubbed.
RSpec.describe Agentic::RubyLlmChat, "on_request" do
  include WebMock::API

  around { |example| VCR.turned_off { example.run } }
  after { WebMock.reset! }

  let(:context) do
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = "https://llm.example.test/v1"
    end
  end
  let(:messages) { [{role: "system", content: "Be brief."}, {role: "user", content: "Hi"}] }
  let(:config) { Agentic::LlmConfig.new(model: "test-model", temperature: 0.2) }

  before do
    stub_request(:post, "https://llm.example.test/v1/responses").to_return(
      status: 200, headers: {"Content-Type" => "application/json"},
      body: {id: "r", object: "response", model: "test-model", status: "completed",
             output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "Hello"}]}],
             usage: {input_tokens: 3, output_tokens: 1, total_tokens: 4}}.to_json
    )
  end

  it "hands the observer the payload that is sent, and where it goes" do
    seen = []
    runner = described_class.new(context: context, custom_openai_base: true, on_request: ->(payload, info) { seen << [payload, info] })

    runner.run(messages: messages, config: config)

    expect(seen.size).to eq(1)
    payload, info = seen.first
    expect(info).to eq(provider: "openai", host: "https://llm.example.test/v1", protocol: nil)
    assert_requested(:post, "https://llm.example.test/v1/responses") do |request|
      expect(JSON.parse(request.body)).to eq(JSON.parse(JSON.generate(payload)))
    end
  end

  it "observes nothing by default" do
    runner = described_class.new(context: context, custom_openai_base: true)

    expect(runner.run(messages: messages, config: config).content).to eq("Hello")
  end
end
