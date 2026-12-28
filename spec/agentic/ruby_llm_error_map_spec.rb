# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::RubyLlmErrorMap do
  # Stand-ins mirroring ruby_llm 2.2.3's hierarchy, so the map is exercised
  # without the gem loaded.
  before do
    base = Class.new(StandardError) do
      attr_reader :response

      def initialize(response = nil, message = nil)
        @response = response
        super(message || "llm error")
      end
    end
    stub_const("RubyLLM::Error", base)
    stub_const("RubyLLM::UnauthorizedError", Class.new(base))
    stub_const("RubyLLM::ForbiddenError", Class.new(base))
    stub_const("RubyLLM::PaymentRequiredError", Class.new(base))
    stub_const("RubyLLM::RateLimitError", Class.new(base))
    stub_const("RubyLLM::BadRequestError", Class.new(base))
    stub_const("RubyLLM::UnsupportedParameterError", Class.new(RubyLLM::BadRequestError))
    stub_const("RubyLLM::ContextLengthExceededError", Class.new(base))
    stub_const("RubyLLM::ContentFilterError", Class.new(base))
    stub_const("RubyLLM::OverloadedError", Class.new(base))
    stub_const("RubyLLM::ServerError", Class.new(base))
    stub_const("RubyLLM::ServiceUnavailableError", Class.new(base))
    stub_const("RubyLLM::ModelNotFoundError", Class.new(StandardError))
    stub_const("RubyLLM::ConfigurationError", Class.new(StandardError))
  end

  {
    "RubyLLM::UnauthorizedError" => Agentic::Errors::LlmAuthenticationError,
    "RubyLLM::ForbiddenError" => Agentic::Errors::LlmAuthenticationError,
    "RubyLLM::PaymentRequiredError" => Agentic::Errors::LlmAuthenticationError,
    "RubyLLM::RateLimitError" => Agentic::Errors::LlmRateLimitError,
    "RubyLLM::BadRequestError" => Agentic::Errors::LlmInvalidRequestError,
    "RubyLLM::UnsupportedParameterError" => Agentic::Errors::LlmInvalidRequestError,
    "RubyLLM::ContextLengthExceededError" => Agentic::Errors::LlmInvalidRequestError,
    "RubyLLM::ContentFilterError" => Agentic::Errors::LlmRefusalError,
    "RubyLLM::OverloadedError" => Agentic::Errors::LlmServerError,
    "RubyLLM::ServerError" => Agentic::Errors::LlmServerError,
    "RubyLLM::ServiceUnavailableError" => Agentic::Errors::LlmServerError,
    # No status: of unknown cause, which Outcome charges to the composition
    "RubyLLM::Error" => Agentic::Errors::LlmError
  }.each do |source, target|
    it "maps #{source} to #{target.name.split("::").last}" do
      translated = described_class.translate(Object.const_get(source).new(nil, "boom"))

      expect(translated).to be_a(target)
      expect(translated.context[:source]).to eq(source)
    end
  end

  it "keeps auth failures non-retryable so intervention can pause on them" do
    translated = described_class.translate(RubyLLM::UnauthorizedError.new(nil, "bad key"))

    expect(translated.retryable?).to be(false)
    expect(translated.message).to eq("bad key")
  end

  it "maps the plain-StandardError ruby_llm classes" do
    expect(described_class.translate(RubyLLM::ModelNotFoundError.new("no model")))
      .to be_a(Agentic::Errors::LlmInvalidRequestError)
    expect(described_class.translate(RubyLLM::ConfigurationError.new("no key")))
      .to be_a(Agentic::Errors::LlmAuthenticationError)
  end

  it "carries retry-after and the response body for rate limits" do
    response = Struct.new(:body, :headers).new({"error" => {"message" => "slow down"}}, {"retry-after" => "7"})
    translated = described_class.translate(RubyLLM::RateLimitError.new(response, "429"))

    expect(translated.retry_after).to eq(7)
    expect(translated.response).to eq({"error" => {"message" => "slow down"}})
  end

  it "maps Faraday transport failures to timeout and network errors" do
    stub_const("Faraday::TimeoutError", Class.new(StandardError))
    stub_const("Faraday::ConnectionFailed", Class.new(StandardError))

    expect(described_class.translate(Faraday::TimeoutError.new("slow"))).to be_a(Agentic::Errors::LlmTimeoutError)
    network = described_class.translate(Faraday::ConnectionFailed.new("refused"))
    expect(network).to be_a(Agentic::Errors::LlmNetworkError)
    expect(network.retryable?).to be(true)
  end

  describe "Faraday HTTP errors RubyLLM lets through" do
    require "faraday"

    def faraday_error(klass, status, headers: {}, body: nil)
      klass.new(nil, {status: status, headers: headers, body: body})
    end

    it "maps 429 to LlmRateLimitError with retry-after" do
      mapped = described_class.translate(faraday_error(Faraday::TooManyRequestsError, 429, headers: {"retry-after" => "7"}, body: "slow down"))

      expect(mapped).to be_a(Agentic::Errors::LlmRateLimitError)
      expect(mapped.retry_after).to eq(7)
    end

    it "maps 401 and 403 to LlmAuthenticationError" do
      expect(described_class.translate(faraday_error(Faraday::UnauthorizedError, 401))).to be_a(Agentic::Errors::LlmAuthenticationError)
      expect(described_class.translate(faraday_error(Faraday::ForbiddenError, 403))).to be_a(Agentic::Errors::LlmAuthenticationError)
    end

    it "maps 400, 404 and 422 to LlmInvalidRequestError" do
      [[Faraday::BadRequestError, 400], [Faraday::ResourceNotFound, 404], [Faraday::UnprocessableEntityError, 422]].each do |klass, status|
        expect(described_class.translate(faraday_error(klass, status))).to be_a(Agentic::Errors::LlmInvalidRequestError)
      end
    end

    it "maps a RubyLLM::Error by its response's HTTP status (404 and 422 are invalid requests, 529 a server error)" do
      response = ->(status) { Struct.new(:status, :body, :headers).new(status, {}, {}) }

      expect(described_class.translate(RubyLLM::Error.new(response.call(404)))).to be_a(Agentic::Errors::LlmInvalidRequestError)
      expect(described_class.translate(RubyLLM::Error.new(response.call(422)))).to be_a(Agentic::Errors::LlmInvalidRequestError)
      expect(described_class.translate(RubyLLM::Error.new(response.call(529)))).to be_a(Agentic::Errors::LlmServerError)
      expect(described_class.translate(RubyLLM::Error.new(response.call(402)))).to be_a(Agentic::Errors::LlmAuthenticationError)
    end

    it "maps 5xx to LlmServerError and keeps a Hash body" do
      mapped = described_class.translate(faraday_error(Faraday::ServerError, 503, body: {"error" => "down"}))

      expect(mapped).to be_a(Agentic::Errors::LlmServerError)
      expect(mapped.response).to eq({"error" => "down"})
    end

    it "maps a Faraday::Error with no HTTP status to LlmNetworkError" do
      expect(described_class.translate(Faraday::Error.new("socket reset"))).to be_a(Agentic::Errors::LlmNetworkError)
    end

    it "still maps the real Faraday::TimeoutError (a ServerError subclass) to LlmTimeoutError" do
      expect(described_class.translate(Faraday::TimeoutError.new("execution expired"))).to be_a(Agentic::Errors::LlmTimeoutError)
    end
  end

  it "passes agentic errors through untouched" do
    original = Agentic::Errors::LlmServerError.new("already typed")

    expect(described_class.translate(original)).to be(original)
  end

  it "returns nil for exceptions it doesn't know" do
    expect(described_class.translate(ArgumentError.new("nope"))).to be_nil
  end

  it "maps RubyLLM's tool round limit to a non-retryable ToolRoundLimitError" do
    require "ruby_llm"
    translated = described_class.translate(RubyLLM::ToolRoundLimitError.new("Reached the tool round limit (25)."))

    expect(translated).to be_a(Agentic::Errors::ToolRoundLimitError)
    expect(translated).to be_a(Agentic::Errors::LlmError)
    expect(translated.retryable?).to be(false)
    expect(translated.message).to include("tool round limit")
  end
end
