# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::LlmConfig do
  let(:default_config) { described_class.new }
  let(:custom_config) do
    described_class.new(
      model: "gpt-4",
      max_tokens: 500,
      temperature: 0.8,
      top_p: 0.9,
      frequency_penalty: 0.1,
      presence_penalty: 0.2,
      additional_options: {stop: ["END"]}
    )
  end

  describe "#initialize" do
    it "sets default values" do
      expect(default_config.model).to eq("gpt-6-luna")
      expect(default_config.max_tokens).to be_nil
      expect(default_config.temperature).to be_nil
      expect(default_config.provider).to be_nil
      expect(default_config.top_p).to be_nil
      expect(default_config.frequency_penalty).to be_nil
      expect(default_config.presence_penalty).to be_nil
      expect(default_config.additional_options).to eq({})
    end

    it "allows custom values" do
      expect(custom_config.model).to eq("gpt-4")
      expect(custom_config.max_tokens).to eq(500)
      expect(custom_config.temperature).to eq(0.8)
      expect(custom_config.top_p).to eq(0.9)
      expect(custom_config.frequency_penalty).to eq(0.1)
      expect(custom_config.presence_penalty).to eq(0.2)
      expect(custom_config.additional_options).to eq({stop: ["END"]})
    end
  end

  describe "DEFAULT_MODEL" do
    it "is a model RubyLLM knows, with no shutdown date in its registry" do
      info = RubyLLM.models.find(described_class::DEFAULT_MODEL, provider: :openai)

      expect(info.metadata.to_h.transform_keys(&:to_sym)[:shutdown_date]).to be_nil
    end
  end

  describe "attr_accessors" do
    it "allows reading and writing all attributes" do
      config = described_class.new

      config.model = "new-model"
      expect(config.model).to eq("new-model")

      config.max_tokens = 100
      expect(config.max_tokens).to eq(100)

      config.temperature = 0.5
      expect(config.temperature).to eq(0.5)

      config.top_p = 0.8
      expect(config.top_p).to eq(0.8)

      config.frequency_penalty = 0.3
      expect(config.frequency_penalty).to eq(0.3)

      config.presence_penalty = 0.4
      expect(config.presence_penalty).to eq(0.4)

      config.additional_options = {logit_bias: {123 => -100}}
      expect(config.additional_options).to eq({logit_bias: {123 => -100}})
    end
  end

  describe "#provider" do
    it "normalizes a String or Symbol to a lowercase Symbol" do
      expect(described_class.new(provider: " Anthropic ").provider).to eq(:anthropic)

      config = described_class.new
      config.provider = "gemini"
      expect(config.provider).to eq(:gemini)
      config.provider = nil
      expect(config.provider).to be_nil
    end
  end

  describe "#provider_options" do
    it "is empty by default, so providers that reject penalties never see them" do
      expect(default_config.provider_options).to eq({})
    end

    it "carries the sampling settings that were set, plus additional options" do
      expect(custom_config.provider_options).to eq(top_p: 0.9, frequency_penalty: 0.1, presence_penalty: 0.2, stop: ["END"])
    end

    it "symbolizes additional option keys" do
      config = described_class.new(additional_options: {"service_tier" => "flex"})

      expect(config.provider_options).to eq(service_tier: "flex")
    end
  end

  describe "#merge" do
    it "returns self when there is nothing to override" do
      expect(default_config.merge({})).to be(default_config)
      expect(default_config.merge(nil)).to be(default_config)
    end

    it "overrides attributes on a copy" do
      merged = custom_config.merge("temperature" => 0.1, "provider" => "anthropic", "model" => "claude-sonnet-4-5")

      expect([merged.model, merged.provider, merged.temperature, merged.max_tokens]).to eq(["claude-sonnet-4-5", :anthropic, 0.1, 500])
      expect([custom_config.model, custom_config.provider, custom_config.temperature]).to eq(["gpt-4", nil, 0.8])
    end

    it "adds unknown keys to the copy's additional options" do
      merged = custom_config.merge(seed: 7)

      expect(merged.additional_options).to eq(stop: ["END"], seed: 7)
      expect(custom_config.additional_options).to eq(stop: ["END"])
    end
  end
end
