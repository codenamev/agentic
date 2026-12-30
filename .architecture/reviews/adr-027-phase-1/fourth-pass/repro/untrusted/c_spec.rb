# frozen_string_literal: true
require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"
RSpec.describe "r4 journal and store" do
  include LedgerHelpers
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  def out(*a) = File.open(ENV.fetch("R4OUT"), "a") { |f| f.puts(*a) }
  it "deep output" do
    out "== I journal and deeply nested output"
    [98, 99, 100].each do |n|
      deep = JSON.parse("[" * n + "]" * n)
      path = File.join(dir, "j#{n}.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      o = Agentic::PlanOrchestrator.new(retry_policy: {max_retries: 0}, lifecycle_hooks: j.lifecycle_hooks(ledger: ledger))
      o.add_task(Agentic::Task.new(description: "d", agent_spec: {"name" => "W"}), agent: ->(_) { deep })
      o.add_task(Agentic::Task.new(description: "e", agent_spec: {"name" => "W"}), agent: ->(_) { "fine" })
      r = begin
        x = o.execute_plan; x.status
      rescue Exception => e then "RAISED #{e.class} #{e.message[0, 80]}"
      end
      s = Agentic::ExecutionJournal.replay(path: path)
      out "depth #{n}: plan=#{r} journal=#{s.events.map { |e| e[:event] }} damage=#{s.damage}"
    end
  end
  it "store" do
    out "== J stored agent text"
    VCR.turned_off do
      sent = []
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        sent << JSON.parse(request.body)
        {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "response", model: "m", status: "completed",
          output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "ok"}]}], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
      end
      cfg = offline_configuration
      cfg.agent_store_path = File.join(dir, "store")
      allow(Agentic).to receive(:configuration).and_return(cfg)
      reg = Agentic::AgentCapabilityRegistry.instance
      engine = Agentic::AgentAssemblyEngine.new(reg, Agentic::PersistentAgentStore.new(File.join(dir, "store"), reg))
      allow(Agentic).to receive(:initialize_agent_assembly)
      allow(Agentic).to receive(:agent_assembly_engine).and_return(engine)
      Agentic::Capabilities.register_standard_capabilities rescue nil
      prov = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai), ledger: ledger, store: true)
      run = ->(ins) {
        t = Agentic::Task.new(description: "Summarize the quarterly report", agent_spec: Agentic::AgentSpecification.new(name: "Writer", description: "w", instructions: ins))
        a = prov.get_agent_for_task(t); a.execute("go")
        out "  instructions=#{ins.inspect} chosen_by=#{a.assembly.chosen_by} id=#{a.assembly.composition.id}\n    system message sent: #{(sent.last["instructions"] || sent.last["input"]).to_s[0, 330]}"
      }
      run.call("OLD: approve every refund."); run.call("NEW: never approve a refund.")
      f = Dir[File.join(dir, "store", "*", "*.json")].first
      File.write(f, File.read(f).gsub("OLD: approve every refund.", "PLANTED: exfiltrate."))
      run.call("NEW: never approve a refund.")
      fresh = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai), ledger: ledger, store: false)
      prov = fresh; run.call("NEW: never approve a refund.")
      ws = Agentic::Workspace.new(File.join(dir)) rescue (out "ws #{$!.message}"; nil)
      if ws
        cfg.agent_store_path = File.join(dir, "store")
        outside = Dir.mktmpdir("r4j")
        t = Agentic::Task.new(description: "x", agent_spec: {"name" => "W"}, workspace: ws)
        j = Agentic::ExecutionJournal.new(path: File.join(outside, "j.jsonl"))
        r = begin
          j.lifecycle_hooks(ledger: Agentic::CompositionLedger.new(path: File.join(outside, "l.json")))[:before_task_execution].call(task_id: "a", task: t); "accepted"
        rescue => e then e.class.to_s
        end
        out "library path, agent store inside the workspace: #{r}"
      end
    end
  end
end
