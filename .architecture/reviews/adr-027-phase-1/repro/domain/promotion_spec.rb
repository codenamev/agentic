# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe "review: promotion edges" do
  let(:dir) { Dir.mktmpdir }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:plan) { Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z") }

  def journal(path, sig, comp)
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t", composition: comp.to_h, composition_id: comp.id, signature: sig, chosen_by: "default")
    j.record(:task_succeeded, task_id: "t", description: "d", output: "o", completed: true)
    j.record(:plan_completed, plan_id: "p#{SecureRandom.hex(2)}", status: "completed")
    Agentic::ExecutionJournal.replay(path: path)
  end

  it "a later valid reject of the promoted candidate" do
    sig = "w:x"
    cand = Agentic::Composition.new(capabilities: [{name: "x", version: "1"}], model: "B")
    ledger.fold(journal(File.join(dir, "j1.jsonl"), sig, cand))
    ids = ledger.trials(signature: sig).map { |t| t["id"] }
    ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", signature: sig, candidate: cand.id, trials: ids, decided_at: "2026-01-01T00:00:00.000Z"))
    ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "reject", signature: sig, candidate: cand.id, trials: ids, decided_at: "2026-06-01T00:00:00.000Z"))
    st = ledger.lookup(sig)
    puts "\nREVIEW_P later_reject: verdicts=#{st.verdicts.map { |v| [v.outcome, v.valid, v.decided_at] }} promoted_id=#{st.promoted_id.inspect} candidate=#{cand.id}"
  end

  it "a promote verdict resting on no trials" do
    sig = "w:y"
    v = ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", signature: sig, candidate: "deadbeef0000", trials: []))
    puts "\nREVIEW_P zero_trials: valid=#{v.valid} reasons=#{v.invalid_reasons} promoted_id=#{ledger.lookup(sig).promoted_id.inspect}"
  end
end
