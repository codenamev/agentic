# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::LlmResponse do
  def turn(content, input: 10, output: 5, tool_results: [], denied: false, raw: nil)
    message = RubyLLM::Message.new(role: :assistant, content: content, model: "gpt-4o-2024-08-06",
      input_tokens: input, output_tokens: output, raw: raw)
    Agentic::ChatTurn.new(message: message, tool_results: tool_results, input_tokens: input,
      output_tokens: output, denied: denied)
  end

  let(:json_turn) { turn('{"key": "value"}', raw: {"id" => "response-123"}) }
  let(:text_turn) { turn("Plain text response", input: 8, output: 3) }
  let(:refusal_text) { "I'm sorry, I can't help with that." }

  let(:llm_error) do
    Agentic::Errors::LlmNetworkError.new("Network error", network_exception: StandardError.new("Connection failed"))
  end

  let(:refusal_error) do
    Agentic::Errors::LlmRefusalError.new(refusal_text, refusal_category: :harmful_content)
  end

  let(:success) { described_class.success({"key" => "value"}, turn: json_turn) }
  let(:refusal) { described_class.refusal(refusal_text) }
  let(:failure) { described_class.error(llm_error) }

  describe "#initialize" do
    it "keeps the content and reads stats from the turn" do
      response = described_class.new(content: {"key" => "value"}, turn: json_turn)

      expect(response.content).to eq({"key" => "value"})
      expect(response.refusal).to be_nil
      expect(response.error).to be_nil
      expect(response.stats).to be_a(Agentic::GenerationStats)
      expect([response.stats.prompt_tokens, response.stats.completion_tokens, response.stats.total_tokens]).to eq([10, 5, 15])
      expect(response.stats.model).to eq("gpt-4o-2024-08-06")
      expect(response.stats.id).to eq("response-123")
    end

    it "keeps the RubyLLM message's hash as raw_response" do
      response = described_class.new(content: "Plain text response", turn: text_turn)

      expect(response.raw_response).to include(role: :assistant, content: "Plain text response",
        model: "gpt-4o-2024-08-06", tool_results: [], tool_denied: false)
    end

    it "has no stats or raw response without a turn" do
      response = described_class.new(error: llm_error)

      expect(response.stats).to be_nil
      expect(response.raw_response).to be_nil
      expect(response.tool_results).to eq([])
      expect(response).not_to be_tool_denied
    end

    it "handles refusal errors" do
      response = described_class.new(refusal: refusal_text, refusal_error: refusal_error)

      expect(response.refusal).to eq(refusal_text)
      expect(response.refusal_error).to eq(refusal_error)
      expect(response.refusal_category).to eq(:harmful_content)
    end
  end

  describe "tool activity" do
    it "carries the turn's tool results and denial" do
      response = described_class.success("Done.", turn: turn("Done.", tool_results: ["denied"], denied: true))

      expect(response.tool_results).to eq(["denied"])
      expect(response).to be_tool_denied
    end

    it "reports no tools when none ran" do
      expect(success.tool_results).to eq([])
      expect(success).not_to be_tool_denied
    end
  end

  describe ".success" do
    it "creates a successful response" do
      expect(success.content).to eq({"key" => "value"})
      expect(success.successful?).to be true
      expect(success.refused?).to be false
      expect(success.error?).to be false
    end

    it "works without a turn" do
      expect(described_class.success("Test response").content).to eq("Test response")
    end
  end

  describe ".refusal" do
    it "creates a refusal response" do
      expect(refusal.refusal).to eq(refusal_text)
      expect(refusal.successful?).to be false
      expect(refusal.refused?).to be true
      expect(refusal.error?).to be false
      expect(refusal.content).to be_nil
    end

    it "accepts a refusal error" do
      response = described_class.refusal(refusal_text, refusal_error, turn: text_turn)

      expect(response.refusal).to eq(refusal_text)
      expect(response.refusal_error).to eq(refusal_error)
      expect(response.refusal_category).to eq(:harmful_content)
      expect(response.retryable_refusal?).to be false
      expect(response.stats.prompt_tokens).to eq(8)
    end
  end

  describe ".error" do
    it "creates an error response" do
      response = described_class.error(llm_error, turn: json_turn)

      expect(response.error).to eq(llm_error)
      expect(response.successful?).to be false
      expect(response.refused?).to be false
      expect(response.error?).to be true
      expect(response.stats.prompt_tokens).to eq(10)
    end
  end

  describe "#refused?" do
    it "is true for a refusal error alone" do
      expect(described_class.new(refusal_error: refusal_error)).to be_refused
    end

    it "is false for successes and errors" do
      expect(success).not_to be_refused
      expect(failure).not_to be_refused
    end
  end

  describe "#refusal_category" do
    it "returns nil for non-refusals" do
      expect(success.refusal_category).to be_nil
    end
  end

  describe "#retryable_refusal?" do
    it "returns false for non-refusals" do
      expect(success.retryable_refusal?).to be false
    end

    it "returns true for clarification refusals" do
      clarification_error = Agentic::Errors::LlmRefusalError.new(
        "I need more clarification",
        refusal_category: :needs_clarification
      )

      expect(described_class.refusal("I need more clarification", clarification_error).retryable_refusal?).to be true
    end
  end

  describe "#error?" do
    it "is true only for errors" do
      expect(failure.error?).to be true
      expect(success.error?).to be false
      expect(refusal.error?).to be false
    end
  end

  describe "#raise_if_error!" do
    it "raises the error if one occurred" do
      expect { failure.raise_if_error! }.to raise_error(Agentic::Errors::LlmNetworkError)
    end

    it "does nothing if no error occurred" do
      expect { success.raise_if_error! }.not_to raise_error
    end
  end

  describe "#to_h" do
    it "returns content for successful responses" do
      hash = success.to_h

      expect(hash[:content]).to eq({"key" => "value"})
      expect(hash[:refusal]).to be_nil
      expect(hash[:error]).to be_nil
      expect(hash[:refusal_category]).to be_nil
      expect(hash[:stats]).to include(prompt_tokens: 10, model: "gpt-4o-2024-08-06")
    end

    it "returns refusal for refusals" do
      hash = refusal.to_h

      expect(hash[:refusal]).to eq(refusal_text)
      expect(hash[:content]).to be_nil
      expect(hash[:error]).to be_nil
    end

    it "returns refusal category for categorized refusals" do
      hash = described_class.refusal(refusal_text, refusal_error).to_h

      expect(hash[:refusal]).to eq(refusal_text)
      expect(hash[:refusal_category]).to eq(:harmful_content)
      expect(hash[:retryable]).to be false
      expect(hash[:content]).to be_nil
      expect(hash[:error]).to be_nil
    end

    it "returns error information for errors" do
      hash = failure.to_h

      expect(hash[:error][:message]).to eq("Network error")
      expect(hash[:error][:type]).to eq("Agentic::Errors::LlmNetworkError")
      expect(hash[:content]).to be_nil
      expect(hash[:refusal]).to be_nil
      expect(hash[:refusal_category]).to be_nil
      expect(hash[:stats]).to be_nil
    end
  end
end
