# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::GenerationStats do
  let(:generation_stats) do
    described_class.new(
      id: "gen-123",
      prompt_tokens: 50,
      completion_tokens: 150,
      total_tokens: 200,
      raw_stats: {"usage" => {"prompt_tokens" => 50, "completion_tokens" => 150, "total_tokens" => 200}}
    )
  end

  describe "#initialize" do
    it "sets the id, prompt_tokens, completion_tokens, and total_tokens" do
      expect(generation_stats.id).to eq("gen-123")
      expect(generation_stats.prompt_tokens).to eq(50)
      expect(generation_stats.completion_tokens).to eq(150)
      expect(generation_stats.total_tokens).to eq(200)
    end

    it "sets the raw_stats" do
      expect(generation_stats.raw_stats).to eq({
        "usage" => {
          "prompt_tokens" => 50,
          "completion_tokens" => 150,
          "total_tokens" => 200
        }
      })
    end
  end

  describe "#usage_reported?" do
    it "defaults to true for directly constructed stats" do
      expect(generation_stats).to be_usage_reported
    end
  end

  describe "#to_h" do
    it "returns a hash representation of the generation statistics" do
      expect(generation_stats.to_h).to eq({
        id: "gen-123",
        prompt_tokens: 50,
        completion_tokens: 150,
        total_tokens: 200
      })
    end
  end

  describe ".from_turn" do
    def turn(input: 50, output: 150, model: "gpt-4o-2024-08-06", raw: nil)
      message = RubyLLM::Message.new(role: :assistant, content: "hi", model: model, raw: raw)
      Agentic::ChatTurn.new(message: message, input_tokens: input, output_tokens: output)
    end

    it "creates a GenerationStats from a chat turn" do
      stats = described_class.from_turn(turn(raw: {"id" => "gen-123", "usage" => {"input_tokens" => 50}}))

      expect(stats).to be_a(described_class)
      expect(stats.id).to eq("gen-123")
      expect([stats.prompt_tokens, stats.completion_tokens, stats.total_tokens]).to eq([50, 150, 200])
      expect(stats.raw_stats).to eq("input_tokens" => 50)
      expect(stats).to be_usage_reported
    end

    it "reads the model that answered" do
      stats = described_class.from_turn(turn)

      expect(stats.model).to eq("gpt-4o-2024-08-06")
      expect(stats.to_h).to include(model: "gpt-4o-2024-08-06")
    end

    it "leaves the model nil when the provider didn't name one" do
      expect(described_class.from_turn(turn(model: nil)).model).to be_nil
    end

    it "counts a half-known usage as reported" do
      stats = described_class.from_turn(turn(output: nil))

      expect([stats.prompt_tokens, stats.completion_tokens, stats.total_tokens]).to eq([50, 0, 50])
      expect(stats).to be_usage_reported
    end

    it "zero-fills unknown usage and says it wasn't reported" do
      stats = described_class.from_turn(turn(input: nil, output: nil))

      expect(stats.id).to eq("")
      expect([stats.prompt_tokens, stats.completion_tokens, stats.total_tokens]).to eq([0, 0, 0])
      expect(stats.raw_stats).to eq({})
      expect(stats).not_to be_usage_reported
    end
  end
end
