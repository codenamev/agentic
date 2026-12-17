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

  describe ".from_response" do
    let(:response) do
      {
        "id" => "gen-123",
        "usage" => {
          "prompt_tokens" => 50,
          "completion_tokens" => 150,
          "total_tokens" => 200
        }
      }
    end

    it "creates a GenerationStats from an API response" do
      stats = described_class.from_response(response)
      expect(stats).to be_a(described_class)
      expect(stats.id).to eq("gen-123")
      expect(stats.prompt_tokens).to eq(50)
      expect(stats.completion_tokens).to eq(150)
      expect(stats.total_tokens).to eq(200)
      expect(stats.raw_stats).to eq(response)
    end

    it "reads the model the provider reported" do
      stats = described_class.from_response(response.merge("model" => "gpt-4o-2024-08-06"))
      expect(stats.model).to eq("gpt-4o-2024-08-06")
      expect(stats.to_h).to include(model: "gpt-4o-2024-08-06")
    end

    it "leaves the model nil when the response doesn't name one" do
      expect(described_class.from_response(response).model).to be_nil
      expect(described_class.from_response(nil).model).to be_nil
    end

    it "handles missing or incomplete data gracefully" do
      incomplete_response = {"id" => "gen-123"}
      stats = described_class.from_response(incomplete_response)
      expect(stats).to be_a(described_class)
      expect(stats.id).to eq("gen-123")
      expect(stats.prompt_tokens).to eq(0)
      expect(stats.completion_tokens).to eq(0)
      expect(stats.total_tokens).to eq(0)
      expect(stats.raw_stats).to eq(incomplete_response)
    end

    it "reports usage only when the response carries a usage block" do
      expect(described_class.from_response(response)).to be_usage_reported
      expect(described_class.from_response({"id" => "x", "choices" => []})).not_to be_usage_reported
      expect(described_class.from_response(nil)).not_to be_usage_reported
    end

    it "handles nil response gracefully" do
      stats = described_class.from_response(nil)
      expect(stats).to be_a(described_class)
      expect(stats.id).to eq("")
      expect(stats.prompt_tokens).to eq(0)
      expect(stats.completion_tokens).to eq(0)
      expect(stats.total_tokens).to eq(0)
      expect(stats.raw_stats).to eq({})
    end
  end

  describe "cost" do
    let(:base) { {"id" => "r1", "usage" => {"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}} }

    it "reads a complete cost from the response" do
      stats = described_class.from_response(base.merge("cost" => {"total" => 0.0012, "complete" => true}))

      expect(stats.cost).to eq(0.0012)
      expect(stats.cost_complete?).to be(true)
      expect(stats.to_h).to include(cost: 0.0012, cost_complete: true)
    end

    it "keeps a partial cost as a lower bound flagged incomplete" do
      stats = described_class.from_response(base.merge("cost" => {"total" => 0.0004, "complete" => false}))

      expect(stats.cost).to eq(0.0004)
      expect(stats.cost_complete?).to be(false)
      expect(stats.to_h).to include(cost: 0.0004, cost_complete: false)
    end

    it "is nil and incomplete when the response carries no cost" do
      stats = described_class.from_response(base)

      expect(stats.cost).to be_nil
      expect(stats.cost_complete?).to be(false)
      expect(stats.to_h).not_to include(:cost, :cost_complete)
    end
  end
end
