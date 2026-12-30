# frozen_string_literal: true
require "spec_helper"
require "tmpdir"
require_relative "../support/trials_helpers"
RSpec.describe "r4 same id, other prompt" do
  include TrialsHelpers
  it "compares" do
    VCR.turned_off do
      sent = []
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        sent << JSON.parse(request.body)
        {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "response", model: "m", status: "completed",
          output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "ok"}]}], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
      end
      cfg = offline_configuration
      allow(Agentic).to receive(:configuration).and_return(cfg)
      Agentic::Capabilities.register_standard_capabilities rescue nil
      ins = "Never approve a refund."
      t = Agentic::Task.new(description: "zzz", agent_spec: Agentic::AgentSpecification.new(name: "Writer", description: "w", instructions: ins))
      a = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai), ledger: nil).get_agent_for_task(t)
      a.execute("go")
      c = a.assembly.composition
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1},
        "base" => {"role" => "Writer", "purpose" => "w", "instructions" => ins, "model" => "test-model", "provider" => "openai",
          "settings" => {"temperature" => a.llm_client.config.temperature, "max_tokens" => a.llm_client.config.max_tokens}.compact,
          "capabilities" => c.capabilities.map { |x| {"name" => x[:name], "version" => x[:version]} }},
        "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}])
      as = Agentic::Trials::Assembly.new(m, Agentic::Trials::Design.conditions(m).first)
      tc = as.composition(configuration: cfg)
      r = Agentic::Trials::Subject.new(as, configuration: cfg).render(Agentic::Trials::Suite::Task.new(id: "t", input: "go", assertions: [], scorer: nil, held_out: false, version: "1"))
      File.open(ENV.fetch("R4OUT"), "a") do |f|
        f.puts "runtime id=#{c.id} trial id=#{tc.id} same=#{c.id == tc.id}"
        f.puts "RUNTIME: #{(sent.last["instructions"] || sent.last["input"].first).to_s.inspect}"
        f.puts "TRIAL:   #{(r["payload"]["instructions"] || r["payload"]["input"].first).to_s.inspect}"
        f.puts c.to_h.inspect, tc.to_h.inspect unless c.id == tc.id
      end
    end
  end
end
