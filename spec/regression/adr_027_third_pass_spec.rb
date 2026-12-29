# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

# The third adversarial review pass of ADR-027 Phase 1
# (.architecture/reviews/adr-027-phase-1-adversarial.md, "Third pass"). Each
# example pins a finding's fix, and failed on a84ff92.
RSpec.describe "ADR-027 Phase 1, third review pass" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("agentic_third_pass") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }

  before do
    Agentic::AgentCapabilityRegistry.instance.clear
    spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes", version: "1.0.0")
    Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
  end

  after { FileUtils.remove_entry(dir) }

  describe "T1: only a person changes the running composition" do
    let(:registry) { Agentic::AgentCapabilityRegistry.instance }
    let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
    let(:signature) { "writer:summarize" }
    let(:strategy) do
      Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai,
        candidate_models: [{model: "model-b", provider: "openai"}, {model: "model-c", provider: "openai"}])
    end
    let(:default) { strategy.candidates(requirements, registry)[0] }
    let(:alt) { strategy.candidates(requirements, registry)[1] }
    let(:other) { strategy.candidates(requirements, registry)[2] }

    # Folds one plan of attempts, each [event, fields]
    def attempts(composition, *lines, at: nil, into: ledger)
      path = File.join(dir, "run-#{SecureRandom.hex(4)}.jsonl")
      journal = Agentic::ExecutionJournal.new(path: path)
      lines.each_with_index do |(event, fields), i|
        journal.record(:agent_built, task_id: "t#{i}", description: "d", signature: signature, composition_id: composition.id,
          composition: composition.to_h, chosen_by: "default", reason: "r")
        journal.record(event, {task_id: "t#{i}", description: "d", at: at&.utc&.iso8601(3)}.compact.merge(fields))
      end
      journal.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
      into.fold(Agentic::ExecutionJournal.replay(path: path))
    end

    def failed(type) = [:task_failed, {error: "e", error_type: type}]

    def server_error = failed("Agentic::Errors::LlmServerError")

    def timeout = failed("Agentic::Errors::LlmTimeoutError")

    def pause = failed("Agentic::Errors::ToolInputRequiredError")

    # alt passes all its trials, and a person approves its verdict
    def approve_alt!
      plan, = trial_run!(ledger, dir: dir, signature: signature, results: {default => [false] * 8, alt => [true] * 8})
      verdict = promote!(ledger, signature: signature, candidate: alt, current: default, plan: plan)
      approve!(ledger, signature: signature, candidate: alt)
      verdict
    end

    def pick = strategy.choose(requirements, registry)

    it "keeps the default after a failure an untrusted request triggered (U1)" do
      attempts(default, failed("Agentic::Errors::LlmInvalidRequestError"))

      expect(pick).to have_attributes(composition: default, chosen_by: "default")
    end

    it "keeps the default when a trial fold with no judge and no approval favours a candidate (semantics B1)" do
      trial_run!(ledger, dir: dir, signature: signature, results: {default => [false] * 8, alt => [true] * 8})

      expect(pick).to have_attributes(composition: default, chosen_by: "default")
      expect(pick.reason).to include("#{alt.id} scores 0.90 (8/8)")
    end

    it "falls back from a held-back approved composition to the default, never to an untried one (U2)" do
      approve_alt!
      expect(pick.composition).to eq(alt)

      attempts(alt, *[server_error] * 3)

      expect(pick).to have_attributes(composition: default, chosen_by: "default")
      expect(pick.reason).to include("#{alt.id} approved but held back: 3 errors in a row (LlmServerError)")
    end

    it "only alerts when the default's own breaker is open" do
      attempts(default, *[server_error] * 3)

      expect(pick.composition).to eq(default)
      expect(pick.to_journal[:breaker_open]).to contain_exactly(include("composition_id" => default.id, "count" => 3))
    end

    it "doesn't count pauses for a person toward the breaker (U2)" do
      approve_alt!
      attempts(alt, *[pause] * 5)

      expect(pick.composition).to eq(alt)
    end

    it "counts consecutive errors of any type (semantics M2)" do
      approve_alt!
      attempts(alt, server_error, timeout, server_error)

      expect(pick.composition).to eq(default)
    end

    it "lets an approved composition be tried again after the cooldown (semantics M2)" do
      approve_alt!
      attempts(alt, *[server_error] * 3, at: Time.now + 1)
      expect(pick.composition).to eq(default)

      allow(Time).to receive(:now).and_return(Time.now + 3600)
      expect(pick.composition).to eq(alt)
    end

    it "orders the breaker by when attempts happened, not when they were folded (semantics M3)" do
      attempts(alt, [:task_succeeded, {output: "ok"}], at: Time.now)
      attempts(alt, *[server_error] * 3, at: Time.now - 60)

      expect(ledger.lookup(signature)[alt.id].breaker).to be_nil
    end

    it "keeps an approval in force when another candidate gets a newer promote (U5)" do
      approve_alt!
      plan, ids = trial_run!(ledger, dir: dir, signature: signature, results: {default => [false] * 8, other => [true] * 8})
      promote!(ledger, signature: signature, candidate: other, current: default, plan: plan, trials: ids)

      expect(ledger.lookup(signature).promoted_id).to eq(alt.id)
    end

    it "keeps an approval in force through a re-proof that agrees, and ends it on one that doesn't (semantics M6)" do
      approve_alt!
      plan, ids = trial_run!(ledger, dir: dir, signature: signature, results: {default => [false] * 8, alt => [true] * 8})
      promote!(ledger, signature: signature, candidate: alt, current: default, plan: plan, trials: ids)
      expect(ledger.lookup(signature).promoted_id).to eq(alt.id)

      allow(Agentic.logger).to receive(:warn)
      plan, ids = trial_run!(ledger, dir: dir, signature: signature, results: {default => [true] * 8, alt => [false] * 8})
      promote!(ledger, signature: signature, candidate: alt, current: default, plan: plan, trials: ids, outcome: "reject")
      expect(ledger.lookup(signature).promoted_id).to be_nil
      expect(Agentic.logger).to have_received(:warn).with(/approval .* no longer in force/)
    end

    it "refuses to reset a breaker nothing has, or with no one named" do
      attempts(default, server_error)

      expect { ledger.reset_breaker(signature, "nope", by: "Ada") }.to raise_error(ArgumentError, /nope/)
      expect { ledger.reset_breaker(signature, default.id, by: " ") }.to raise_error(ArgumentError, /who/)
    end
  end
end
