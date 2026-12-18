# frozen_string_literal: true

require "spec_helper"
require "json"

# LlmClient#complete with an output schema, through real RubyLLM chats and
# provider parsers, against two providers' HTTP APIs. Only the HTTP
# responses are stubbed (hand-written, in each provider's wire shape); no
# network, no real keys.
RSpec.describe "Provider-agnostic structured completion" do
  include WebMock::API

  around do |example|
    original = Agentic.instance_variable_get(:@configuration)
    VCR.turned_off { example.run }
  ensure
    Agentic.instance_variable_set(:@configuration, original)
    WebMock.reset!
  end

  let(:schema) do
    Agentic::StructuredOutputs::Schema.new("verdict") do |s|
      s.string(:answer)
      s.number(:confidence)
    end
  end
  let(:messages) { [{role: "system", content: "Answer in JSON."}, {role: "user", content: "Is Ruby fun?"}] }
  let(:verdict) { {"answer" => "yes", "confidence" => 0.9} }

  # Credentials as a user would set them in code, none from the environment
  def configure
    saved = %w[OPENAI_ACCESS_TOKEN AGENTIC_API_TOKEN AGENTIC_API_BASE_URL OPENAI_BASE_URL AGENTIC_TOOLS].to_h { |key| [key, ENV.delete(key)] }
    config = Agentic::LegacyConfiguration.new
    yield config
    Agentic.instance_variable_set(:@configuration, config)
  ensure
    saved.each { |key, value| ENV[key] = value if value }
  end

  context "with Anthropic's Messages API" do
    let(:endpoint) { "https://api.anthropic.com/v1/messages" }

    before do
      configure { |c| c.ruby_llm { |r| r.anthropic_api_key = "sk-ant-test" } }

      stub_request(:post, endpoint).to_return(
        status: 200,
        headers: {"Content-Type" => "application/json"},
        body: {
          id: "msg_01XFDUDYJgAACzvnptvVoYEL",
          type: "message",
          role: "assistant",
          model: "claude-sonnet-4-5-20250929",
          content: [{type: "text", text: JSON.generate(verdict)}],
          stop_reason: "end_turn",
          stop_sequence: nil,
          usage: {input_tokens: 42, output_tokens: 17, cache_creation_input_tokens: 0, cache_read_input_tokens: 0}
        }.to_json
      )
    end

    it "parses the structured reply and reports Anthropic's model and tokens" do
      llm_config = Agentic::LlmConfig.new(model: "claude-sonnet-4-5", provider: :anthropic)

      response = Agentic::LlmClient.new(llm_config).complete(messages, output_schema: schema, fail_on_error: true)

      expect(response).to be_successful
      expect(response.content).to eq(verdict)
      expect(response.stats.model).to eq("claude-sonnet-4-5-20250929")
      expect([response.stats.prompt_tokens, response.stats.completion_tokens, response.stats.total_tokens]).to eq([42, 17, 59])
      expect(response.stats.id).to eq("msg_01XFDUDYJgAACzvnptvVoYEL")
    end

    it "sends the key, the system prompt and the schema in Anthropic's shape, and no unset penalties" do
      llm_config = Agentic::LlmConfig.new(model: "claude-sonnet-4-5", provider: :anthropic, temperature: 0.3)

      Agentic::LlmClient.new(llm_config).complete(messages, output_schema: schema, fail_on_error: true)

      assert_requested(:post, endpoint) do |request|
        body = JSON.parse(request.body)
        expect(request.headers["X-Api-Key"]).to eq("sk-ant-test")
        expect(body["model"]).to start_with("claude-sonnet-4-5") # RubyLLM may resolve the alias to a dated id
        expect(body["temperature"]).to eq(0.3)
        expect(JSON.generate(body["system"])).to include("Answer in JSON.")
        expect(body.dig("output_config", "format", "type")).to eq("json_schema")
        expect(body.dig("output_config", "format", "schema", "properties").keys).to eq(%w[answer confidence])
        expect(body.keys).not_to include("top_p", "frequency_penalty", "presence_penalty")
      end
    end

    it "lets RubyLLM resolve the provider from the model name" do
      response = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "claude-sonnet-4-5"))
        .complete(messages, output_schema: schema, fail_on_error: true)

      expect(response.content).to eq(verdict)
      assert_requested(:post, endpoint)
    end
  end

  context "with OpenAI's Responses API (a reasoning model)" do
    let(:endpoint) { "https://api.openai.com/v1/responses" }

    before do
      configure { |c| c.access_token = "sk-openai-test" }

      stub_request(:post, endpoint).to_return(
        status: 200,
        headers: {"Content-Type" => "application/json"},
        body: {
          id: "resp_67ccd2bed1ec8190b14f964abc0542670bb6a6b452d3795b",
          object: "response",
          created_at: 1_741_476_542,
          status: "completed",
          model: "gpt-5-nano-2025-08-07",
          output: [{
            type: "message",
            id: "msg_67ccd2bf17f0819081ff3bb2cf6508e60bb6a6b452d3795b",
            status: "completed",
            role: "assistant",
            content: [{type: "output_text", text: JSON.generate(verdict), annotations: []}]
          }],
          usage: {input_tokens: 36, output_tokens: 12, total_tokens: 48,
                  input_tokens_details: {cached_tokens: 0}, output_tokens_details: {reasoning_tokens: 0}}
        }.to_json
      )
    end

    it "parses the structured reply and reports OpenAI's model and tokens" do
      response = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-5-nano", provider: :openai))
        .complete(messages, output_schema: schema, fail_on_error: true)

      expect(response).to be_successful
      expect(response.content).to eq(verdict)
      expect(response.stats.model).to eq("gpt-5-nano-2025-08-07")
      expect([response.stats.prompt_tokens, response.stats.completion_tokens, response.stats.total_tokens]).to eq([36, 12, 48])
    end

    it "sends the bearer token and a strict JSON schema" do
      Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-5-nano", provider: :openai))
        .complete(messages, output_schema: schema, fail_on_error: true)

      assert_requested(:post, endpoint) do |request|
        body = JSON.parse(request.body)
        expect(request.headers["Authorization"]).to eq("Bearer sk-openai-test")
        expect(body.dig("text", "format", "type")).to eq("json_schema")
        expect(body.dig("text", "format", "strict")).to be(true)
        expect(body.keys).not_to include("top_p", "frequency_penalty", "presence_penalty")
      end
    end

    it "reads an OpenAI refusal from the response body" do
      stub_request(:post, endpoint).to_return(
        status: 200,
        headers: {"Content-Type" => "application/json"},
        body: {
          id: "resp_refused", object: "response", status: "completed", model: "gpt-5-nano-2025-08-07",
          output: [{type: "message", id: "msg_r", role: "assistant",
                    content: [{type: "refusal", refusal: "I can't help with that."}]}],
          usage: {input_tokens: 20, output_tokens: 6, total_tokens: 26}
        }.to_json
      )

      response = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-5-nano", provider: :openai))
        .complete(messages, output_schema: schema)

      expect(response).to be_refused
      expect(response.refusal).to eq("I can't help with that.")
      expect(response.stats.total_tokens).to eq(26)
    end
  end

  # gpt-4o and other non-reasoning OpenAI models go through Chat Completions:
  # ruby_llm 2.2.3 always adds include: ["reasoning.encrypted_content"] to a
  # Responses request, which OpenAI rejects for them with a 400
  context "with OpenAI Chat Completions (a non-reasoning model)" do
    let(:endpoint) { "https://api.openai.com/v1/chat/completions" }

    before do
      configure { |c| c.access_token = "sk-openai-test" }

      stub_request(:post, endpoint).to_return(
        status: 200,
        headers: {"Content-Type" => "application/json"},
        body: {
          id: "chatcmpl-B9MBs8CjcvOU2jLn4n570S5qMJKcT",
          object: "chat.completion",
          created: 1_741_570_283,
          model: "gpt-4o-2024-08-06",
          choices: [{
            index: 0,
            message: {role: "assistant", content: JSON.generate(verdict), refusal: nil},
            finish_reason: "stop"
          }],
          usage: {prompt_tokens: 36, completion_tokens: 12, total_tokens: 48}
        }.to_json
      )
    end

    it "parses the structured reply and reports OpenAI's model and tokens" do
      response = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-4o", provider: :openai))
        .complete(messages, output_schema: schema, fail_on_error: true)

      expect(response).to be_successful
      expect(response.content).to eq(verdict)
      expect(response.stats.model).to eq("gpt-4o-2024-08-06")
      expect([response.stats.prompt_tokens, response.stats.completion_tokens, response.stats.total_tokens]).to eq([36, 12, 48])
    end

    it "sends a strict JSON schema and none of the Responses-only fields OpenAI rejects" do
      Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-4o", provider: :openai))
        .complete(messages, output_schema: schema, fail_on_error: true)

      assert_requested(:post, endpoint) do |request|
        body = JSON.parse(request.body)
        expect(request.headers["Authorization"]).to eq("Bearer sk-openai-test")
        expect(body.dig("response_format", "type")).to eq("json_schema")
        expect(body.dig("response_format", "json_schema", "strict")).to be(true)
        expect(body.keys).not_to include("include", "store", "top_p", "frequency_penalty", "presence_penalty")
      end
      assert_not_requested(:post, "https://api.openai.com/v1/responses")
    end

    it "reads a Chat Completions refusal" do
      stub_request(:post, endpoint).to_return(
        status: 200,
        headers: {"Content-Type" => "application/json"},
        body: {
          id: "chatcmpl-refused", object: "chat.completion", model: "gpt-4o-2024-08-06",
          choices: [{index: 0, message: {role: "assistant", content: nil, refusal: "I can't help with that."}, finish_reason: "stop"}],
          usage: {prompt_tokens: 20, completion_tokens: 6, total_tokens: 26}
        }.to_json
      )

      response = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-4o", provider: :openai))
        .complete(messages, output_schema: schema)

      expect(response).to be_refused
      expect(response.refusal).to eq("I can't help with that.")
    end
  end
end
