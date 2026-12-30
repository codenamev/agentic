# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::LegacyConfiguration do
  around do |example|
    original = Agentic.instance_variable_get(:@configuration)
    example.run
  ensure
    Agentic.instance_variable_set(:@configuration, original)
  end

  def fresh_configuration(token: nil, base_url: nil)
    config = nil
    without_env("OPENAI_ACCESS_TOKEN", "AGENTIC_API_TOKEN", "AGENTIC_API_BASE_URL", "OPENAI_BASE_URL") do
      config = described_class.new
    end
    config.access_token = token
    config.api_base_url = base_url
    config
  end

  def without_env(*keys)
    saved = keys.to_h { |key| [key, ENV.delete(key)] }
    yield
  ensure
    saved.each { |key, value| ENV[key] = value if value }
  end

  describe "#validate!" do
    it "raises ConfigurationError when neither token nor base URL is set" do
      config = fresh_configuration

      expect { config.validate! }.to raise_error(
        Agentic::Errors::ConfigurationError, /No LLM credentials configured/
      )
    end

    it "passes with an access token" do
      config = fresh_configuration(token: "sk-real")
      expect(config.validate!).to eq(config)
    end

    it "passes with only a base URL (local endpoints)" do
      config = fresh_configuration(base_url: "http://localhost:11434/v1")
      expect(config.validate!).to eq(config)
    end

    it "passes with another provider's key set for agentic through RubyLLM" do
      config = fresh_configuration.ruby_llm { |r| r.anthropic_api_key = "sk-ant-test" }

      expect(config.validate!).to eq(config)
    end

    it "passes with a provider key from RubyLLM's global configuration" do
      config = fresh_configuration
      original = RubyLLM.config.gemini_api_key
      RubyLLM.config.gemini_api_key = "gm-test"

      expect(config.validate!).to eq(config)
    ensure
      RubyLLM.config.gemini_api_key = original
    end

    it "mentions provider keys in the error" do
      expect { fresh_configuration.validate! }.to raise_error(Agentic::Errors::ConfigurationError, /RubyLLM\.configure/)
    end
  end

  describe "defaults" do
    it "does not invent a placeholder token" do
      config = fresh_configuration
      expect(config.access_token).to be_nil
    end
  end

  describe "credentials from the environment" do
    def configuration_from(env)
      without_env("OPENAI_ACCESS_TOKEN", "AGENTIC_API_TOKEN", "AGENTIC_API_BASE_URL", "OPENAI_BASE_URL") do
        env.each { |key, value| ENV[key] = value }
        described_class.new
      ensure
        env.each_key { |key| ENV.delete(key) }
      end
    end

    it "uses OPENAI_ACCESS_TOKEN for OpenAI when no base URL is set" do
      config = configuration_from("OPENAI_ACCESS_TOKEN" => "sk-openai")
      expect(config.access_token).to eq("sk-openai")
      expect(config.api_base_url).to be_nil
    end

    it "pairs OPENAI_ACCESS_TOKEN with OPENAI_BASE_URL" do
      config = configuration_from(
        "OPENAI_ACCESS_TOKEN" => "sk-openai", "OPENAI_BASE_URL" => "https://proxy.example/v1"
      )
      expect(config.access_token).to eq("sk-openai")
      expect(config.api_base_url).to eq("https://proxy.example/v1")
    end

    it "prefers AGENTIC_API_TOKEN when both tokens are set" do
      config = configuration_from(
        "OPENAI_ACCESS_TOKEN" => "sk-openai",
        "AGENTIC_API_TOKEN" => "sk-or-agentic",
        "AGENTIC_API_BASE_URL" => "https://openrouter.ai/api/v1"
      )
      expect(config.access_token).to eq("sk-or-agentic")
      expect(config.api_base_url).to eq("https://openrouter.ai/api/v1")
    end

    it "never sends OPENAI_ACCESS_TOKEN to an AGENTIC_API_BASE_URL host" do
      expect(Agentic.logger).to receive(:warn).with(/Not sending OPENAI_ACCESS_TOKEN to the AGENTIC_API_BASE_URL host/)
      config = configuration_from(
        "OPENAI_ACCESS_TOKEN" => "sk-openai", "AGENTIC_API_BASE_URL" => "http://ollama.lan:11434/v1"
      )
      expect(config.access_token).to be_nil
      expect(config.validate!).to eq(config)
    end

    it "treats blank variables as unset" do
      config = configuration_from(
        "AGENTIC_API_TOKEN" => "", "AGENTIC_API_BASE_URL" => "  ", "OPENAI_ACCESS_TOKEN" => "sk-openai"
      )
      expect(config.access_token).to eq("sk-openai")
      expect(config.api_base_url).to be_nil
    end

    it "drops an env OPENAI_ACCESS_TOKEN when code points api_base_url at another host" do
      config = configuration_from("OPENAI_ACCESS_TOKEN" => "sk-openai")
      expect(Agentic.logger).to receive(:warn).with(/Not sending OPENAI_ACCESS_TOKEN to the api_base_url host/)
      config.api_base_url = "https://openrouter.ai/api/v1"
      expect(config.access_token).to be_nil
    end

    it "keeps an env OPENAI_ACCESS_TOKEN when api_base_url is set to OPENAI_BASE_URL" do
      config = configuration_from(
        "OPENAI_ACCESS_TOKEN" => "sk-openai", "OPENAI_BASE_URL" => "https://proxy.example/v1"
      )
      config.api_base_url = "https://proxy.example/v1"
      expect(config.access_token).to eq("sk-openai")
    end

    it "keeps a token assigned in code wherever api_base_url points" do
      config = configuration_from("OPENAI_ACCESS_TOKEN" => "sk-openai")
      config.access_token = "sk-or-explicit"
      config.api_base_url = "https://openrouter.ai/api/v1"
      expect(config.access_token).to eq("sk-or-explicit")
    end

    it "keeps AGENTIC_API_TOKEN when code changes api_base_url" do
      config = configuration_from("AGENTIC_API_TOKEN" => "sk-agentic")
      config.api_base_url = "https://openrouter.ai/api/v1"
      expect(config.access_token).to eq("sk-agentic")
    end

    it "sends AGENTIC_API_TOKEN to OPENAI_BASE_URL too (the neutral token goes anywhere)" do
      config = configuration_from(
        "AGENTIC_API_TOKEN" => "sk-agentic", "OPENAI_BASE_URL" => "https://proxy.example/v1"
      )
      expect(config.access_token).to eq("sk-agentic")
    end
  end

  describe "#ruby_llm_context" do
    it "copies RubyLLM's global configuration without changing it" do
      original = RubyLLM.config.anthropic_api_key
      RubyLLM.config.anthropic_api_key = "sk-ant-global"
      config = fresh_configuration(token: "sk-agentic")

      context = config.ruby_llm_context

      expect(context.config.anthropic_api_key).to eq("sk-ant-global")
      expect(context.config.openai_api_key).to eq("sk-agentic")
      expect(RubyLLM.config.openai_api_key).not_to eq("sk-agentic")
    ensure
      RubyLLM.config.anthropic_api_key = original
    end

    it "applies ruby_llm blocks in order, after agentic's OpenAI overlay, to agentic's copy only" do
      config = fresh_configuration(token: "sk-agentic")
      config.ruby_llm { |r| r.openai_api_key = "sk-from-block" }
      config.ruby_llm { |r| r.request_timeout = 42 }

      context = config.ruby_llm_context

      expect(context.config.openai_api_key).to eq("sk-from-block")
      expect(context.config.request_timeout).to eq(42)
      expect(RubyLLM.config.request_timeout).not_to eq(42)
    end

    it "turns RubyLLM's own retries off, even when a block sets them: RetryHandler is the one layer (#164)" do
      config = fresh_configuration(token: "sk-agentic")
      config.ruby_llm { |r| r.max_retries = 5 }

      expect(config.ruby_llm_context.config.max_retries).to eq(0)
      expect(RubyLLM.config.max_retries).not_to eq(0)
    end

    it "never lets a global OpenAI key ride along to a custom base URL" do
      original = RubyLLM.config.openai_api_key
      RubyLLM.config.openai_api_key = "sk-global-openai"
      config = fresh_configuration(base_url: "http://lan-box:11434/v1")

      context = config.ruby_llm_context

      expect(context.config.openai_api_base).to eq("http://lan-box:11434/v1")
      expect(context.config.openai_api_key).to eq("local")
    ensure
      RubyLLM.config.openai_api_key = original
    end

    it "leaves RubyLLM's OpenAI key alone when agentic has no token or base URL" do
      original = RubyLLM.config.openai_api_key
      RubyLLM.config.openai_api_key = "sk-global-openai"

      expect(fresh_configuration.ruby_llm_context.config.openai_api_key).to eq("sk-global-openai")
      expect(fresh_configuration.configured_providers).to include(:openai)
    ensure
      RubyLLM.config.openai_api_key = original
    end

    it "needs a block" do
      expect { fresh_configuration.ruby_llm }.to raise_error(ArgumentError, /needs a block/)
    end
  end

  describe "LlmClient fail-fast" do
    it "raises at construction when unconfigured, not at request time" do
      Agentic.instance_variable_set(:@configuration, fresh_configuration)

      expect { Agentic::LlmClient.new(Agentic::LlmConfig.new) }.to raise_error(
        Agentic::Errors::ConfigurationError
      )
    end

    it "constructs with a placeholder token for base-URL-only setups" do
      Agentic.instance_variable_set(
        :@configuration,
        fresh_configuration(base_url: "http://localhost:11434/v1")
      )

      client = Agentic::LlmClient.new(Agentic::LlmConfig.new)
      expect(client.transport).to be_a(Agentic::RubyLlmChat)
      expect(client.transport.context.config.openai_api_key).to eq("local")
    end
  end

  describe "#candidate_models" do
    it "is empty by default" do
      without_env("AGENTIC_CANDIDATE_MODELS") do
        expect(described_class.new.candidate_models).to eq([])
      end
    end

    it "reads comma-separated model names from AGENTIC_CANDIDATE_MODELS" do
      ENV["AGENTIC_CANDIDATE_MODELS"] = " gpt-4o-mini, ,claude-haiku-4-5 "
      expect(described_class.new.candidate_models).to eq([
        {model: "gpt-4o-mini", provider: nil}, {model: "claude-haiku-4-5", provider: nil}
      ])
    ensure
      ENV.delete("AGENTIC_CANDIDATE_MODELS")
    end

    it "takes model names or model/provider hashes" do
      config = fresh_configuration
      config.candidate_models = ["gpt-4o-mini", {"model" => "claude-haiku-4-5", "provider" => :anthropic}, {model: ""}]

      expect(config.candidate_models).to eq([
        {model: "gpt-4o-mini", provider: nil}, {model: "claude-haiku-4-5", provider: "anthropic"}
      ])
    end
  end
end
