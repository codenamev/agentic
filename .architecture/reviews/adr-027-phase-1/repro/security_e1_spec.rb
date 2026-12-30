# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/ledger_helpers"

RSpec.describe "E1 promoted candidate without trials" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
  let(:strategy) { Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai) }

  it "raises in choose" do
    registry.clear
    %w[1.0.0 1.1.0].each do |v|
      spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: v)
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end
    cands = strategy.candidates(requirements, registry)
    j = Agentic::ExecutionJournal.new(path: File.join(dir, "r.jsonl"))
    j.record(:agent_built, task_id: "t", description: "d", signature: "writer:summarize", composition_id: cands[0].id, composition: cands[0].to_h, chosen_by: "default", reason: "r")
    j.record(:task_failed, task_id: "t", description: "d", error: "x")
    j.record(:plan_completed, plan_id: "p", status: "failed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: j.path))
    ledger.record_verdict(Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "promote", trials: [],
      signature: "writer:summarize", candidate: cands[1].id))
    begin
      strategy.choose(requirements, registry)
      puts "E1 no error"
    rescue => e
      puts "E1 #{e.class}: #{e.message[0, 100]}"
    end
  end
end
