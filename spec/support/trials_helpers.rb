# frozen_string_literal: true

require "json"
require "tmpdir"

# Builders for trial specs: suites, matrices, an offline configuration and
# a stubbed OpenAI-compatible Responses endpoint that records each body.
module TrialsHelpers
  include WebMock::API

  ENDPOINT = "https://llm.example.test/v1/responses"

  # A configuration built in code with a fake key and a custom base URL
  # (so RubyLLM can't price the model: its cost is unknown). No
  # environment key reaches it.
  def offline_configuration(base: "https://llm.example.test/v1")
    saved = %w[OPENAI_ACCESS_TOKEN AGENTIC_API_TOKEN AGENTIC_API_BASE_URL OPENAI_BASE_URL AGENTIC_TOOLS].to_h { |key| [key, ENV.delete(key)] }
    config = Agentic::LegacyConfiguration.new
    config.access_token = "test-key"
    config.api_base_url = base if base
    config
  ensure
    saved.each { |key, value| ENV[key] = value if value }
  end

  def suite_data(tasks: nil, **extra)
    {"name" => "arith", "version" => "1", "estimated_cost_per_run" => 0.01,
     "judge" => {"version" => "j1", "error_rate" => 0.0},
     "tasks" => tasks || [
       {"id" => "add", "input" => "What is 2 + 2?", "assertions" => [{"type" => "contains", "value" => "4"}]},
       {"id" => "mul", "input" => "What is 3 * 3?", "assertions" => [{"type" => "contains", "value" => "9"}]}
     ]}.merge(extra)
  end

  def matrix_data(factors: nil, **extra)
    {"name" => "hint",
     "base" => {"role" => "tester", "instructions" => "Answer with a number.", "model" => "test-model",
                "provider" => "openai", "settings" => {"temperature" => 0}},
     "factors" => factors || [
       {"name" => "hint", "levels" => [{"name" => "off"},
         {"name" => "on", "instructions" => [{"id" => "steps", "version" => "2", "text" => "Think step by step."}]}]}
     ],
     "effect_of_interest" => 0.5}.merge(extra)
  end

  def suite(**options)
    Agentic::Trials::Suite.new(suite_data(**options))
  end

  def matrix(**options)
    Agentic::Trials::Matrix.new(matrix_data(**options))
  end

  # Stubs the endpoint; the block maps a parsed request body to reply text
  def stub_model(&reply)
    bodies = []
    stub_request(:post, ENDPOINT).to_return do |request|
      body = JSON.parse(request.body)
      bodies << request.body
      text = reply ? reply.call(body) : "4 and 9"
      {status: 200, headers: {"Content-Type" => "application/json"},
       body: {id: "resp_1", object: "response", model: "test-model-2026-01-01", status: "completed",
              output: [{type: "message", id: "msg_1", role: "assistant",
                        content: [{type: "output_text", text: text}]}],
              usage: {input_tokens: 10, output_tokens: 2, total_tokens: 12}}.to_json}
    end
    bodies
  end

  def runner(suite: self.suite, matrix: self.matrix, **options)
    Agentic::Trials::Runner.new(suite: suite, matrix: matrix, configuration: offline_configuration,
      out: File.join(@trial_dir, "out"), io: StringIO.new, seed: 7, repetitions: 1, budget: 10.0,
      underpowered: true, **options)
  end
end
