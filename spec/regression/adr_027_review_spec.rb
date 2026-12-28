# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

# Regression specs for the adversarial review of ADR-027 Phase 1 (PR #174,
# .architecture/reviews/adr-027-phase-1-adversarial.md). Each example is
# built from a reviewer's reproduction (named in its description, under
# .architecture/reviews/adr-027-phase-1/repro/) and failed on 6d24609.
#
# Where the fix added an API (CompositionLedger#record_plan), the setup
# calls it only when it exists, so the example fails on 6d24609 by its
# assertion, not by a missing method.
RSpec.describe "ADR-027 Phase 1 adversarial review" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("adr027_review") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:signature) { "writer:text_generation" }
  let(:comp_a) { Agentic::Composition.new(model: "a") }
  let(:comp_b) { Agentic::Composition.new(model: "b") }
  let(:comp_c) { Agentic::Composition.new(model: "c") }
  let(:plan) do
    Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
  end
  let(:expiry) { {"expires_at" => (Time.now.utc + 86_400).iso8601} }

  after { FileUtils.remove_entry(dir) }

  def record_plan
    ledger.record_plan(plan) if ledger.respond_to?(:record_plan)
  end

  # One runtime-shaped journal: agent_built, outcome, extra lines, plan_completed
  def journal(name, composition, event:, task_id: "t1", outcome: {}, extra: [], sig: signature)
    path = File.join(dir, name)
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: task_id, description: "d", composition_id: composition.id, signature: sig,
      composition: composition.to_h, chosen_by: "default", reason: "r")
    j.record(event, task_id: task_id, description: "d", **outcome)
    extra.each { |e| j.record(*e) }
    j.record(:plan_completed, plan_id: "p-#{name}", status: "completed")
    path
  end

  def fold(path, **options)
    ledger.fold(Agentic::ExecutionJournal.replay(path: path), **options)
  end

  def verdict(outcome: "promote", trials: [], candidate: comp_b, current: nil, sig: signature, **options)
    Agentic::Verdict.new(plan: plan.reference, outcome: outcome, trials: trials, signature: sig,
      candidate: candidate.id, current: current&.id, validity: expiry, **options)
  end

  # B1: a promote can rest on nothing (security A1, A2, A4; systems R1, R3, R4; r_uses.rb)
  describe "B1: record_verdict validates what a verdict rests on" do
    it "refuses a promote with no trials (A1, R1)" do
      record_plan
      fold(journal("a.jsonl", comp_a, event: :task_succeeded), evaluation: evaluation("t1" => false))
      recorded = ledger.record_verdict(verdict(candidate: comp_a))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "refuses a promote resting on another composition's trials in another slot (A2)" do
      record_plan
      fold(journal("c.jsonl", comp_c, event: :task_succeeded), evaluation: evaluation("t1" => true))
      recorded = ledger.record_verdict(verdict(trials: [ledger.trials.first["id"]], current: comp_a, sig: "other:slot"))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup("other:slot").promoted_id).to be_nil
    end

    it "refuses a promote resting on unjudged trials (R4)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded))
      recorded = ledger.record_verdict(verdict(trials: ledger.trials.map { |t| t["id"] }))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "sets decided_at itself, so a far-future verdict can't outrank later ones (A4)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      recorded = ledger.record_verdict(verdict(trials: ids, decided_at: "9999-01-01T00:00:00.000Z"))

      expect(Time.iso8601(recorded.decided_at)).to be < Time.now + 60
    end

    it "requires an expiry, and refuses a use count it can't enforce (r_uses.rb)" do
      no_expiry = Agentic::Verdict.new(plan: plan.reference, outcome: "promote", trials: ["x"], signature: signature, candidate: comp_b.id)
      uses = Agentic::Verdict.new(plan: plan.reference, outcome: "promote", trials: ["x"], signature: signature,
        candidate: comp_b.id, validity: expiry.merge("uses" => 0))

      expect { ledger.record_verdict(no_expiry) }.to raise_error(ArgumentError, /expires_at/)
      expect { ledger.record_verdict(uses) }.to raise_error(ArgumentError, /uses/)
    end

    it "refuses a plan the ledger didn't store before the trials, even if its date is backdated (M7)" do
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      recorded = ledger.record_verdict(verdict(trials: ledger.trials.map { |t| t["id"] }))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "never crashes selection on a promoted candidate with no trials in the slot (R3, E1)" do
      registry = Agentic::AgentCapabilityRegistry.instance
      %w[1.0.0 1.1.0].each do |version|
        spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: version)
        registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
      end
      requirements = {"summarize" => {importance: 1.0, version_constraint: nil}}
      strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai)
      default, variant = strategy.candidates(requirements, registry)
      record_plan
      fold(journal("r.jsonl", default, event: :task_succeeded, sig: "writer:summarize"), evaluation: evaluation("t1" => true))
      ledger.record_verdict(verdict(trials: [], candidate: variant, sig: "writer:summarize"))

      expect { strategy.choose(requirements, registry) }.not_to raise_error
    end
  end

  # B2: a newer reject doesn't override an older promote (security A3; systems R2; domain promotion_spec)
  describe "B2: the latest valid verdict per candidate decides" do
    it "revokes a promote when a later verdict rejects the same candidate (A3)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      ledger.record_verdict(verdict(trials: ids))
      ledger.record_verdict(verdict(outcome: "reject", trials: ids))

      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "revokes a promote when a later valid verdict is inconclusive" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      ledger.record_verdict(verdict(trials: ids))
      ledger.record_verdict(verdict(outcome: "inconclusive", trials: ids))

      expect(ledger.lookup(signature).promoted_id).to be_nil
    end
  end
end
