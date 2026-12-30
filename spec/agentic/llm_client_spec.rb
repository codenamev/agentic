# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::LlmClient do
  let(:config) { Agentic::LlmConfig.new(model: "gpt-4", temperature: 0.7) }
  let(:access_token) { "test-token" }
  let(:messages) { [{role: "user", content: "Test message"}] }

  before(:all) { require "ruby_llm" }

  before do
    allow(Agentic.configuration).to receive(:access_token).and_return(access_token)
    allow(Agentic.configuration).to receive(:api_base_url).and_return(nil)
    allow(Agentic.logger).to receive(:error)
    allow(Agentic.logger).to receive(:warn)
    # Exercise retry logic without real backoff waits
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep)
  end

  # A turn as RubyLlmChat returns it, around a real RubyLLM::Message
  def turn(content, raw: nil, tool_results: [], denied: false, input: 10, output: 5, model: "gpt-4")
    message = RubyLLM::Message.new(role: :assistant, content: content, model: model, raw: raw,
      input_tokens: input, output_tokens: output)
    Agentic::ChatTurn.new(message: message, tool_results: tool_results, input_tokens: input,
      output_tokens: output, denied: denied)
  end

  describe ".new" do
    it "runs turns through RubyLlmChat on a private RubyLLM context" do
      client = described_class.new(config)

      expect(client.transport).to be_a(Agentic::RubyLlmChat)
      expect(client.transport.context.config.openai_api_key).to eq(access_token)
      expect(RubyLLM.config.openai_api_key).not_to eq(access_token)
      expect(client.transport.instance_variable_get(:@custom_openai_base)).to be(false)
    end

    it "points the context at a custom base URL and treats it as OpenAI-compatible" do
      allow(Agentic.configuration).to receive(:api_base_url).and_return("http://localhost:11434/v1")

      transport = described_class.new(config).transport

      expect(transport.context.config.openai_api_base).to eq("http://localhost:11434/v1")
      expect(transport.instance_variable_get(:@custom_openai_base)).to be(true)
    end

    it "fails fast when no provider has credentials" do
      allow(Agentic.configuration).to receive(:access_token).and_return(nil)
      allow(Agentic.configuration).to receive(:configured_providers).and_return([])

      expect { described_class.new(config) }.to raise_error(Agentic::Errors::ConfigurationError)
    end

    it "sends complete() through a real RubyLLM chat and keeps the LlmResponse contract" do
      chat = double("RubyLLM::Chat")
      allow_any_instance_of(RubyLLM::Context).to receive(:chat).and_return(chat)
      allow(chat).to receive(:with_temperature).and_return(chat)
      allow(chat).to receive(:with_provider_options).and_return(chat) # the Responses include workaround
      allow(chat).to receive(:add_message)
      allow(chat).to receive(:tokens).and_return(nil)
      allow(chat).to receive(:complete).and_return(RubyLLM::Message.new(role: :assistant, content: "hi back", model: "gpt-4"))

      response = described_class.new(config).complete(messages)

      expect(response).to be_successful
      expect(response.content).to eq("hi back")
      expect(response.stats.model).to eq("gpt-4")
    end

    it "keeps RubyLLM's typed error instead of rewrapping it as a generic LlmError" do
      chat = double("RubyLLM::Chat")
      allow_any_instance_of(RubyLLM::Context).to receive(:chat).and_return(chat)
      allow(chat).to receive(:with_temperature).and_return(chat)
      allow(chat).to receive(:with_provider_options).and_return(chat) # the Responses include workaround
      allow(chat).to receive(:add_message)
      allow(chat).to receive(:complete).and_raise(RubyLLM::UnauthorizedError.new("Invalid API key"))

      expect {
        described_class.new(config).complete(messages, fail_on_error: true, use_retries: false)
      }.to raise_error(Agentic::Errors::LlmAuthenticationError)
    end

    context "when a tool pauses or resumes the chat (ADR-023 point 7)" do
      let(:transport) { double("RubyLlmChat") }
      let(:llm_client) { described_class.new(config).tap { |c| allow(c).to receive(:transport).and_return(transport) } }
      let(:pause) do
        Agentic::Errors::ToolInputRequiredError.new(
          [{"id" => "q1", "kind" => "approval", "message" => "Run it?"}],
          chat_state: {"messages" => []}
        )
      end

      it "hands tool_resume to the transport" do
        resume = {"answers" => {"q1" => true}, "chat_state" => {"messages" => []}}
        expect(transport).to receive(:run).with(hash_including(tool_resume: resume)).and_return(turn("done"))

        expect(llm_client.complete(messages, tool_resume: resume).content).to eq("done")
      end

      it "leaves tool_resume off the call when there is none" do
        expect(transport).to receive(:run).with(hash_excluding(:tool_resume, :tools)).and_return(turn("done"))

        llm_client.complete(messages)
      end

      it "tells the transport when tools are off" do
        expect(transport).to receive(:run).with(hash_including(tools: false)).and_return(turn("done"))

        expect(llm_client.complete(messages, tools: false).content).to eq("done")
      end

      it "carries the turn's tool results and denial onto the response" do
        allow(transport).to receive(:run).and_return(turn("done", tool_results: ["denied"], denied: true))

        response = llm_client.complete(messages)

        expect(response.tool_results).to eq(["denied"])
        expect(response).to be_tool_denied
      end

      it "lets the pause through the retry path untouched, with no retry" do
        expect(transport).to receive(:run).once.and_raise(pause)

        expect { llm_client.complete(messages) }.to raise_error(pause)
      end

      it "raises the pause even when fail_on_error is false" do
        allow(transport).to receive(:run).and_raise(pause)

        expect { llm_client.complete(messages, use_retries: false) }.to raise_error(Agentic::Errors::ToolInputRequiredError)
      end
    end

    context "with retry configuration" do
      let(:retry_config) { {max_retries: 5, backoff_factor: 2.0} }

      it "initializes retry handler with configuration" do
        expect(Agentic::RetryHandler).to receive(:new).with(retry_config)

        described_class.new(config, retry_config)
      end
    end

    context "with RetryConfig object" do
      let(:retry_config) { instance_double(Agentic::RetryConfig) }
      let(:retry_handler) { instance_double(Agentic::RetryHandler) }

      before do
        allow(retry_config).to receive(:to_handler).and_return(retry_handler)
      end

      it "converts RetryConfig to handler" do
        client = described_class.new(config, retry_config)
        expect(client.retry_handler).to eq(retry_handler)
      end
    end
  end

  describe "#complete" do
    let(:openai_client) { instance_double(Agentic::RubyLlmChat) }
    let(:success_response) { turn("Test response") }

    subject { described_class.new(config) }

    before do
      allow(Agentic::RubyLlmChat).to receive(:from_configuration).and_return(openai_client)
      allow(openai_client).to receive(:run).and_return(success_response)
    end

    context "with successful response" do
      it "returns successful LlmResponse" do
        result = subject.complete(messages)

        expect(result).to be_a(Agentic::LlmResponse)
        expect(result.success?).to be true
        expect(result.content).to eq("Test response")
      end

      it "runs the turn with the messages and config" do
        expect(openai_client).to receive(:run).with(messages: messages, config: config, schema: nil)

        subject.complete(messages)
      end

      it "reports the turn's usage and model" do
        stats = subject.complete(messages).stats

        expect([stats.prompt_tokens, stats.completion_tokens, stats.total_tokens]).to eq([10, 5, 15])
        expect(stats.model).to eq("gpt-4")
      end

      it "keeps the RubyLLM message's hash as raw_response" do
        expect(subject.complete(messages).raw_response).to include(role: :assistant, content: "Test response")
      end
    end

    context "with structured output schema" do
      let(:schema) { Agentic::StructuredOutputs::Schema.new("result") { |s| s.string(:result) } }
      let(:json_response) { turn('{"result": "success"}') }

      before do
        allow(openai_client).to receive(:run).and_return(json_response)
      end

      it "hands the schema to the transport" do
        expect(openai_client).to receive(:run).with(messages: messages, config: config, schema: schema)

        subject.complete(messages, output_schema: schema)
      end

      it "parses JSON content" do
        result = subject.complete(messages, output_schema: schema)

        expect(result.success?).to be true
        expect(result.content).to eq({"result" => "success"})
      end

      context "with invalid JSON" do
        let(:invalid_json_response) { turn("invalid json") }

        before do
          allow(openai_client).to receive(:run).and_return(invalid_json_response)
        end

        it "handles JSON parse error gracefully" do
          result = subject.complete(messages, output_schema: schema)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmParseError)
        end

        context "with fail_on_error true" do
          it "raises parse error" do
            expect do
              subject.complete(messages, output_schema: schema, fail_on_error: true)
            end.to raise_error(Agentic::Errors::LlmParseError)
          end
        end
      end

      context "with empty content" do
        let(:empty_response) { turn(nil) }

        before do
          allow(openai_client).to receive(:run).and_return(empty_response)
        end

        it "handles empty content error" do
          result = subject.complete(messages, output_schema: schema)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmParseError)
          expect(result.error.message).to include("Empty content returned from LLM")
        end
      end
    end

    context "with an OpenAI Chat Completions refusal" do
      let(:refusal_response) do
        turn("I cannot help with that request",
          raw: {"choices" => [{"message" => {"content" => nil, "refusal" => "I cannot help with that request"}}]})
      end

      before do
        allow(openai_client).to receive(:run).and_return(refusal_response)
      end

      it "handles refusal gracefully" do
        result = subject.complete(messages)

        expect(result.success?).to be false
        expect(result.refusal?).to be true
        expect(result.refusal_reason).to eq("I cannot help with that request")
      end

      context "with fail_on_error true" do
        it "raises refusal error" do
          expect do
            subject.complete(messages, fail_on_error: true)
          end.to raise_error(Agentic::Errors::LlmRefusalError)
        end
      end
    end

    context "with an OpenAI Responses refusal" do
      before do
        raw = Struct.new(:body).new({"output" => [{"type" => "message",
                                                   "content" => [{"type" => "refusal", "refusal" => "Not doing that"}]}]})
        allow(openai_client).to receive(:run).and_return(turn("Not doing that", raw: raw))
      end

      it "reads the refusal from the provider's response body" do
        result = subject.complete(messages)

        expect(result).to be_refused
        expect(result.refusal_reason).to eq("Not doing that")
        expect(result.content).to be_nil
      end
    end

    context "with options override" do
      let(:override_options) { {temperature: 1.0, max_tokens: 100, service_tier: "flex"} }

      it "runs the turn on a copy of the config with the overrides" do
        expect(openai_client).to receive(:run) do |messages:, config:, schema:|
          expect([config.model, config.temperature, config.max_tokens]).to eq(["gpt-4", 1.0, 100])
          expect(config.additional_options).to eq(service_tier: "flex")
          success_response
        end

        subject.complete(messages, options: override_options)
        expect(config.temperature).to eq(0.7)
      end
    end

    context "with a stream callback and a schema" do
      let(:schema) { Agentic::StructuredOutputs::Schema.new("result") { |s| s.string(:result) } }

      it "forwards each streamed delta, then the complete text" do
        allow(openai_client).to receive(:run) do |**_request, &block|
          block.call('{"result": ')
          block.call('"ok"}')
          turn('{"result": "ok"}')
        end
        events = []

        result = subject.complete(messages, output_schema: schema, stream_callback: ->(event, data) { events << [event, data] })

        expect(result.content).to eq("result" => "ok")
        expect(events).to eq([[:token_received, '{"result": '], [:token_received, '"ok"}'], [:stream_complete, '{"result": "ok"}']])
      end

      it "doesn't stream without a schema" do
        expect(openai_client).to receive(:run) { |**_request, &block|
          expect(block).to be_nil
          success_response
        }

        subject.complete(messages, stream_callback: ->(*) {})
      end
    end

    context "with HTTP errors" do
      let(:timeout_error) { Faraday::TimeoutError.new("Request timeout") }
      let(:rate_limit_error) { Faraday::TooManyRequestsError.new("Rate limit exceeded", {status: 429, headers: {}}) }
      let(:auth_error) { Faraday::UnauthorizedError.new("Invalid API key", {status: 401, headers: {}}) }

      context "when timeout error occurs" do
        before do
          allow(openai_client).to receive(:run).and_raise(timeout_error)
        end

        it "maps to LlmTimeoutError" do
          result = subject.complete(messages)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmTimeoutError)
        end

        context "with fail_on_error true" do
          it "raises timeout error" do
            expect do
              subject.complete(messages, fail_on_error: true)
            end.to raise_error(Agentic::Errors::LlmTimeoutError)
          end
        end
      end

      context "when the HTTP layer raises Faraday::TooManyRequestsError" do
        let(:faraday_429) do
          Faraday::TooManyRequestsError.new(nil, {status: 429, headers: {"retry-after" => "1"}, body: "rate limited"})
        end

        it "maps to LlmRateLimitError rather than a generic LlmError" do
          allow(openai_client).to receive(:run).and_raise(faraday_429)

          result = subject.complete(messages, use_retries: false)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmRateLimitError)
          expect(result.error.retry_after).to eq(1)
        end

        it "is retried by RetryHandler and succeeds on the next attempt" do
          calls = 0
          allow(openai_client).to receive(:run) do
            calls += 1
            raise faraday_429 if calls == 1
            success_response
          end

          result = subject.complete(messages, fail_on_error: true)

          expect(result.success?).to be true
          expect(calls).to eq(2)
        end

        # ADR-027 point 6: with RubyLLM's retries off, RetryHandler retries
        # the default path too, and every attempt is kept for the journal
        it "is retried on the default path, keeping every attempt with its outcome" do
          calls = 0
          allow(openai_client).to receive(:run) do
            calls += 1
            raise faraday_429 if calls == 1
            success_response
          end

          result = subject.complete(messages)

          expect(result.success?).to be true
          expect(subject.last_attempts.map { |a| a.slice("attempt", "outcome", "error_type") }).to eq([
            {"attempt" => 1, "outcome" => "error", "error_type" => "Agentic::Errors::LlmRateLimitError"},
            {"attempt" => 2, "outcome" => "ok", "error_type" => nil}
          ])
        end
      end

      context "when rate limit error occurs" do
        before do
          allow(openai_client).to receive(:run).and_raise(rate_limit_error)
        end

        it "maps to LlmRateLimitError" do
          result = subject.complete(messages)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmRateLimitError)
        end
      end

      context "when authentication error occurs" do
        before do
          allow(openai_client).to receive(:run).and_raise(auth_error)
        end

        it "maps to LlmAuthenticationError" do
          result = subject.complete(messages)

          expect(result.success?).to be false
          expect(result.error).to be_a(Agentic::Errors::LlmAuthenticationError)
        end
      end
    end

    context "when the provider error carries a secret" do
      let(:leaky_error) { Faraday::UnauthorizedError.new("Incorrect API key provided: sk-abcdefghijklmnop1234", {status: 401, headers: {}}) }

      before do
        Agentic::Security::Config.configure(enable_pii_detection: true)
        allow(openai_client).to receive(:run).and_raise(leaky_error)
      end

      after { Agentic::Security::Config.reset! }

      it "logs the sanitized message, not the raw one" do
        subject.complete(messages)

        expect(Agentic.logger).to have_received(:error).with(a_string_including("[REDACTED_API_KEY]")).at_least(:once)
        expect(Agentic.logger).not_to have_received(:error).with(a_string_including("sk-abcdefghijklmnop1234"))
      end

      it "keeps the raw message on the returned error" do
        result = subject.complete(messages)

        expect(result.error.message).to include("sk-abcdefghijklmnop1234")
      end
    end

    context "when the provider error body has invalid bytes" do
      let(:garbled) { (+"Incorrect API key provided: sk-abcdefghijklmnop1234 \xFF\xFE").force_encoding("UTF-8") }
      let(:leaky_error) { Faraday::UnauthorizedError.new(garbled, {status: 401, headers: {}}) }

      before do
        Agentic::Security::Config.configure(enable_pii_detection: true)
        allow(openai_client).to receive(:run).and_raise(leaky_error)
      end

      after { Agentic::Security::Config.reset! }

      it "still returns an error result instead of raising out of the rescue" do
        result = nil
        expect { result = subject.complete(messages) }.not_to raise_error

        expect(result.success?).to be false
        expect(result.error).to be_a(Agentic::Errors::LlmAuthenticationError)
        expect(Agentic.logger).not_to have_received(:error).with(a_string_including("sk-abcdefghijklmnop1234"))
      end
    end

    context "with network errors" do
      let(:timeout_error) { Net::ReadTimeout.new("Read timeout") }

      before do
        allow(openai_client).to receive(:run).and_raise(timeout_error)
      end

      it "maps to LlmTimeoutError" do
        result = subject.complete(messages)

        expect(result.success?).to be false
        expect(result.error).to be_a(Agentic::Errors::LlmTimeoutError)
      end
    end

    context "with unexpected errors" do
      let(:unexpected_error) { StandardError.new("Unexpected error") }

      before do
        allow(openai_client).to receive(:run).and_raise(unexpected_error)
      end

      it "maps to generic LlmError" do
        result = subject.complete(messages)

        expect(result.success?).to be false
        expect(result.error).to be_a(Agentic::Errors::LlmError)
      end
    end

    context "with retries disabled" do
      let(:retry_handler) { instance_double(Agentic::RetryHandler) }

      before do
        allow(subject).to receive(:retry_handler).and_return(retry_handler)
      end

      it "does not use retry handler" do
        expect(retry_handler).not_to receive(:with_retry)

        subject.complete(messages, use_retries: false)
      end
    end

    context "with retries enabled" do
      let(:retry_handler) { instance_double(Agentic::RetryHandler) }

      before do
        allow(subject).to receive(:retry_handler).and_return(retry_handler)
        allow(retry_handler).to receive(:with_retry).and_yield
      end

      it "uses retry handler" do
        expect(retry_handler).to receive(:with_retry)

        subject.complete(messages, use_retries: true)
      end

      context "when retries are exhausted" do
        let(:llm_error) { Agentic::Errors::LlmError.new("Persistent error") }

        before do
          allow(retry_handler).to receive(:with_retry).and_raise(llm_error)
        end

        it "handles exhausted retries" do
          result = subject.complete(messages)

          expect(result.success?).to be false
          expect(result.error).to eq(llm_error)
        end
      end
    end
  end

  describe "private methods" do
    subject { described_class.new(config) }

    describe "#extract_message_content" do
      let(:messages) do
        [
          {role: "user", content: "Short message"},
          {"role" => "assistant", "content" => "This is a long response that needs to be truncated. " * 5},
          {role: "system", content: nil}
        ]
      end

      it "extracts and truncates message content" do
        result = subject.send(:extract_message_content, messages)

        expect(result[0]).to eq("user: Short message")
        expect(result[1]).to start_with("assistant: This is a long response")
        expect(result[1]).to end_with("...")
        expect(result[1].length).to be <= 115  # role + ": " + 100 chars + "..."
        expect(result[2]).to eq("system: [no content]")
      end
    end

    describe "#handle_error" do
      let(:error) { Agentic::Errors::LlmError.new("Test error") }

      context "with fail_on_error true" do
        it "raises the error" do
          expect do
            subject.send(:handle_error, error, true)
          end.to raise_error(error)
        end
      end

      context "with fail_on_error false" do
        it "returns error response" do
          result = subject.send(:handle_error, error, false)

          expect(result).to be_a(Agentic::LlmResponse)
          expect(result.success?).to be false
          expect(result.error).to eq(error)
        end
      end
    end
  end
end
