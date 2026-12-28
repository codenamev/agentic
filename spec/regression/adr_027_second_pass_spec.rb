# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# Regression specs for the second adversarial pass on ADR-027 Phase 1
# (PR #174, "Second pass" in .architecture/reviews/adr-027-phase-1-adversarial.md
# and the notes in adr-027-phase-1/second-pass/). Each example is built from
# a reviewer's reproduction and failed on b5473aa.
#
# Where a fix added an API, the setup calls it only when it exists, so an
# example fails on b5473aa by its assertion, not by a missing method.
RSpec.describe "ADR-027 second pass" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("adr027_second") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:configuration) { offline_configuration }
  let(:spec_task) do
    Agentic::Task.new(description: "Add the numbers", input: {}, capabilities: ["summarize"],
      agent_spec: Agentic::AgentSpecification.new(name: "tester", description: "Adds", instructions: "Answer with a number."))
  end

  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic).to receive(:configuration).and_return(configuration)
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    %w[summarize text_generation].each do |name|
      spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
      Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end
  end

  def tasks(count = 20)
    (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  end

  # A verdict matrix over the runtime twin of spec_task: model a (current)
  # against model b (candidate)
  def twin_matrix(**extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "purpose" => "Adds", "instructions" => "Answer with a number.", "model" => "test-model",
                 "provider" => "openai", "settings" => {"temperature" => 0},
                 "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}, {"name" => "text_generation", "version" => "1.0.0"}]},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}],
      **extra)
  end

  # The trial runner's real verdict, folded: b passes every task, a none
  def run_trial(reply: ->(body) { (body["model"] == "test-model-b") ? "ok" : "no" }, **options)
    stub_model { |body| reply.call(body) }
    result = runner(suite: suite(tasks: tasks), matrix: twin_matrix, ledger: ledger, fold: true, **options).run
    allow_judge(result.verdict.judge)
    result
  end

  # Lists a judge in the configuration's allowlist, when there is one
  def allow_judge(identity)
    configuration.judges = [identity] if configuration.respond_to?(:judges=)
  end

  def runtime_choice
    provider = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0),
      ledger: Agentic::CompositionLedger.new(path: ledger.path), candidate_models: [{model: "test-model-b", provider: "openai"}])
    provider.get_agent_for_task(spec_task).assembly
  end

  # The structural finding: selection acted on a promote verdict by itself
  describe "S1: recommend-only selection (ADR-027 Phase 2)" do
    it "doesn't run a promoted composition until a person approves its verdict" do
      result = run_trial
      expect(result.verdict).to have_attributes(valid: true, outcome: "promote")

      # Scores may still favour it (the trials are evidence), but the
      # verdict itself gives no promoted shortcut
      unapproved = runtime_choice
      expect(unapproved.reason).not_to include("promoted by verdict")
      expect(unapproved.reason).to include("not approved")

      ledger.approve(ledger.signatures.first, result.verdict.candidate, by: "Ada") if ledger.respond_to?(:approve)
      approved = runtime_choice
      expect(approved.composition.id).to eq(result.verdict.candidate)
      expect(approved.reason).to include("promoted by verdict #{result.verdict.id}")
    end

    it "refuses an approval no valid promote verdict backs, from the CLI too" do
      errors = StringIO.new
      $stderr = errors
      $stdout = StringIO.new
      begin
        Agentic::CLI.start(["ledger", "approve", "tester:summarize+text_generation", "abc123", "--by", "Ada", "--path", ledger.path])
      rescue SystemExit
        nil
      end
      expect(errors.string).to include("no valid, unexpired promote verdict recommends abc123")
    ensure
      $stderr = STDERR
      $stdout = STDOUT
    end
  end

  # Ledger-level setup for X1, X2 and X6, as the reviewers' scripts build it
  let(:sig) { "writer:text_generation" }
  let(:cur) { Agentic::Composition.new(model: "current") }
  let(:cand) { Agentic::Composition.new(model: "cand") }
  let(:judge) { {"name" => "real judge", "version" => "1"} }
  let(:old_plan) do
    Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {"runs" => 40},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
  end

  def runtime_journal(name, composition, event: :task_succeeded, outcome: {})
    path = File.join(dir, name)
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t1", description: "d", composition_id: composition.id, signature: sig,
      composition: composition.to_h, chosen_by: "default", reason: "r")
    j.record(event, task_id: "t1", description: "d", **outcome)
    j.record(:plan_completed, plan_id: "p-#{name}", status: "completed")
    Agentic::ExecutionJournal.replay(path: path)
  end

  def hand_verdict(candidate:, trials:, outcome: "promote", current: nil, judge: self.judge, plan: old_plan, **options)
    Agentic::Verdict.new(plan: plan.reference, outcome: outcome, trials: trials, signature: sig, candidate: candidate.id,
      current: current&.id, validity: {"expires_at" => (Time.now.utc + 86_400).iso8601}, judge: judge,
      model: {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider}}, **options)
  end

  # The recommending verdict, under either version's name for it
  def recommended(standing)
    standing.respond_to?(:recommendation) ? standing.recommendation : standing.promotion
  end

  # X1: verdicts are asserted, not derived, and anyone can be the judge (integrity r_outcome.rb, r_judge.rb)
  describe "X1: a verdict is derived from its trials, and only a listed judge counts" do
    it "refuses a promote resting on one failed candidate trial (r_outcome.rb)" do
      ledger.record_plan(old_plan)
      ledger.fold(runtime_journal("c1.jsonl", cur), evaluation: evaluation("t1" => true))
      ledger.fold(runtime_journal("b1.jsonl", cand), evaluation: evaluation("t1" => false))
      failed = ledger.trials.find { |t| t["composition_id"] == cand.id }
      recorded = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: [failed["id"]]))

      expect(recorded.valid).to be(false)
    end

    it "refuses a promote whose outcome its own trials contradict, or that falls short of the planned sample" do
      allow_judge(judge)
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [true] * 8, cand => [false] * 8})
      contradicted = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan))
      plan2, ids2 = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, cand => [true] * 8})
      short = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids2.first(4) + ids2.last(4), plan: plan2))

      expect([contradicted.valid, short.valid]).to eq([false, false])
    end

    it "doesn't let an unlisted judge revoke or replace the listed judge's recommendation (r_judge.rb)" do
      allow_judge(judge)
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, cand => [true] * 8})
      real = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan))
      expect(real.valid).to be(true)

      ledger.record_verdict(hand_verdict(candidate: cur, current: cand, trials: ids, plan: plan, outcome: "inconclusive",
        judge: {"name" => "anyone"}, valid: false, invalid_reasons: ["anything"]))
      ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan, outcome: "inconclusive",
        judge: {"name" => "anyone"}, valid: false, invalid_reasons: ["anything"]))
      ledger.record_verdict(hand_verdict(candidate: cur, current: cand, trials: ids, plan: plan, outcome: "reject", judge: {"name" => "anyone"}))

      expect(recommended(ledger.lookup(sig))&.id).to eq(real.id)
    end
  end

  # X2: a caller-chosen verdict id overwrites a stored verdict (integrity r_vid.rb)
  describe "X2: the ledger assigns verdict ids" do
    it "never lets a second verdict overwrite the first under its id" do
      ledger.record_plan(old_plan)
      ledger.fold(runtime_journal("a.jsonl", cur), evaluation: evaluation("t1" => true))
      real = ledger.record_verdict(hand_verdict(candidate: cur, trials: ledger.trials.map { |t| t["id"] }))
      ledger.record_verdict(Agentic::Verdict.new(id: real.id, plan: {}, outcome: "reject", trials: [], signature: sig, candidate: cur.id,
        validity: {"expires_at" => (Time.now.utc + 86_400).iso8601}))

      expect(ledger.to_h["verdicts"].size).to eq(2)
      expect(ledger.to_h["verdicts"].fetch(real.id)["outcome"]).to eq(real.outcome)
    end
  end
end
