# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

RSpec.describe Agentic::CompositionLedger do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("agentic_ledger") }
  let(:ledger_path) { File.join(dir, "ledger.json") }
  let(:ledger) { described_class.new(path: ledger_path) }
  let(:signature) { "writer:text_generation" }
  let(:a) { Agentic::Composition.new(capabilities: [{name: "text_generation", version: "1.0.0"}], model: "model-a") }
  let(:b) { a.with_model("model-b", nil) }

  after { FileUtils.remove_entry(dir) }

  # Writes one journal holding a plan per element of runs, each a list of
  # [composition, outcome] pairs, and replays it. :failure is a reply cut
  # off by the output limit (a failure no verdict source has to name);
  # :error is an attempt that ended in an error (it moves no score).
  def replay(*runs, cost: nil, tokens: nil)
    path = File.join(dir, "run-#{SecureRandom.hex(3)}.jsonl")
    journal = Agentic::ExecutionJournal.new(path: path)
    runs.each do |tasks|
      tasks.each do |composition, outcome|
        task_id = SecureRandom.uuid
        journal.record(:agent_built, task_id: task_id, description: "Write", signature: signature,
          composition_id: composition.id, composition: composition.to_h, chosen_by: "default", reason: "r")
        extra = {}
        extra[:cost] = cost if cost
        extra.merge!(prompt_tokens: 1, completion_tokens: tokens - 1, total_tokens: tokens) if tokens
        case outcome
        when :success then journal.record(:task_succeeded, task_id: task_id, description: "Write", output: "ok", **extra)
        when :failure
          journal.record(:task_succeeded, task_id: task_id, description: "Write", output: "half an", completed: false,
            truncated: true, finish_reason: "max_tokens", **extra)
        when :error
          journal.record(:task_failed, task_id: task_id, description: "Write", error: "429", error_type: "Agentic::Errors::LlmRateLimitError", **extra)
        when :decline then journal.record(:task_declined, task_id: task_id, description: "Write", error: "no")
        when :paused then journal.record(:task_awaiting_human, task_id: task_id, description: "Write", message: "?")
        end
      end
      journal.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    end
    Agentic::ExecutionJournal.replay(path: path)
  end

  describe ".score" do
    it "smooths the success rate so an untried composition sits at 0.5" do
      expect(described_class.score(0, 0)).to eq(0.5)
      expect(described_class.score(0, 1)).to be_within(1e-9).of(1.0 / 3)
      expect(described_class.score(1, 1)).to be_within(1e-9).of(2.0 / 3)
      expect(described_class.score(9, 10)).to be_within(1e-9).of(10.0 / 12)
    end
  end

  describe "#fold" do
    it "records one trial per attempt, with outcomes, tokens and cost; only a judged pass is a success" do
      state = replay([[a, :failure], [b, :success]], cost: 0.25, tokens: 10)
      ledger.fold(state, evaluation: evaluation(state.attempts.last.task_id => true))

      standing = ledger.lookup(signature)
      # A failed attempt's tokens count too: it was billed
      expect(standing[a.id]).to have_attributes(runs: 1, successes: 0, failures: 1, tokens: 10, cost: 0.25)
      expect(standing[b.id]).to have_attributes(runs: 1, successes: 1, failures: 0, evaluated: 1, tokens: 10, cost: 0.25, record: "1/1")
      expect(standing[b.id].composition).to eq(b)
      expect(standing[b.id].score).to be_within(1e-9).of(2.0 / 3)
      expect(ledger.trials.map { |t| t.slice("completed", "passed", "failed", "truncated", "errored", "declined", "verdict_source") }).to eq([
        {"completed" => false, "passed" => false, "failed" => true, "truncated" => true, "errored" => false, "declined" => false,
         "verdict_source" => "cut off by the output limit"},
        {"completed" => true, "passed" => true, "failed" => false, "truncated" => false, "errored" => false, "declined" => false,
         "verdict_source" => "evaluation"}
      ])
    end

    it "records an errored attempt apart: an outage or a pause for a person moves no score" do
      path = File.join(dir, "outage.jsonl")
      journal = Agentic::ExecutionJournal.new(path: path)
      {"t1" => "Agentic::Errors::LlmRateLimitError", "t2" => "Agentic::Errors::LlmServerError",
       "t3" => "Agentic::Errors::LlmAuthenticationError"}.each do |task_id, type|
        journal.record(:agent_built, task_id: task_id, signature: signature, composition_id: a.id, composition: a.to_h, chosen_by: "default", reason: "r")
        journal.record(:task_failed, task_id: task_id, description: "d", error: "no", error_type: type)
      end
      journal.record(:task_awaiting_human, task_id: "t3", description: "d", message: "rotate the key")
      journal.record(:plan_completed, plan_id: "p", status: "awaiting_human")

      ledger.fold(Agentic::ExecutionJournal.replay(path: path))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 0, failures: 0, errored: 3, score: 0.5)
      expect(ledger.trials).to all(include("errored" => true, "passed" => nil, "failed" => false))
    end

    it "records a completed attempt nothing judged as unjudged: it moves no score" do
      ledger.fold(replay([[a, :success]]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 0, successes: 0, unjudged: 1, score: 0.5)
      expect(ledger.trials.first).to include("completed" => true, "passed" => nil)
    end

    it "computes totals from trial records, so folding again counts and charges nothing twice" do
      state = replay([[a, :failure]], cost: 0.5)

      expect(ledger.fold(state)).to eq(state.attempts.map(&:id))
      expect(ledger.fold(state)).to eq([])
      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 1, cost: 0.5, trial_ids: state.attempts.map(&:id))
      expect(ledger.to_h).not_to have_key("signatures")
    end

    it "folds every plan of a growing journal" do
      ledger.fold(replay([[a, :failure]], [[a, :failure]]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 2, failures: 2)
    end

    it "counts declines apart from runs and skips tasks with no outcome" do
      ledger.fold(replay([[a, :decline], [a, :paused]]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 0, declines: 1)
    end

    it "leaves cost and tokens unknown, not zero, when no run reported them" do
      ledger.fold(replay([[a, :success]]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(cost: nil, tokens: nil)
    end

    it "ignores journals with no agent_built lines" do
      ledger.fold(Agentic::ExecutionJournal.replay(path: File.join(dir, "missing.jsonl")))

      expect(ledger.signatures).to be_empty
    end

    it "never un-judges a trial on a later fold without a verdict source" do
      state = replay([[a, :success]])
      ledger.fold(state, evaluation: evaluation(state.attempts.first.task_id => true))
      ledger.fold(state)

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 1, successes: 1)
    end

    # One trial's journal, as the runner writes it. The ledger judges it
    # only when the run registered it, with this composition
    def trial_journal(run_dir, chosen_by: "trial", scheduled: a)
      plan = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      ledger.record_plan(plan)
      schedule_trial!(ledger, "run", plan, "run-t00001", scheduled, signature) if scheduled
      path = File.join(run_dir, "trials", "run-t00001.jsonl")
      journal = Agentic::ExecutionJournal.new(path: path)
      journal.record(:agent_built, task_id: "run-t00001", signature: signature, composition_id: a.id, composition: a.to_h, chosen_by: chosen_by, reason: "r")
      journal.record(:task_succeeded, id: "run-t00001", task_id: "run-t00001", description: "add", output: "5")
      journal.record(:trial_record, record: {trial_id: "run-t00001", run_id: "run", scored: true, passed: false})
      journal.record(:plan_completed, plan_id: "run-t00001", status: "completed")
      Agentic::ExecutionJournal.replay(path: path)
    end

    it "takes the trial runner's judge from trial_record lines, which outrank an evaluation" do
      ledger.fold(trial_journal(File.join(dir, "trial")), evaluation: evaluation("run-t00001" => true))

      expect(ledger.trials.first).to include("passed" => false, "failed" => true, "verdict_source" => "trial judge")
    end

    {"it never registered" => {scheduled: nil}, "it registered with another composition" => {scheduled: Agentic::Composition.new(model: "other")},
     "the runner didn't build" => {chosen_by: "default"}}.each do |name, options|
      it "ignores the trial_record of a trial #{name}" do
        ledger.fold(trial_journal(File.join(dir, "trial"), **options))

        expect(ledger.trials.first).to include("passed" => nil)
        expect(ledger.trials.first).not_to include("case")
      end
    end

    it "judges no trial of a run after it closed, and keeps what it judged before" do
      judged = trial_journal(File.join(dir, "trial"))
      ledger.fold(judged)
      ledger.close_run("run")

      expect(ledger.fold(judged)).to eq([])
      expect(ledger.trials.first).to include("passed" => false, "verdict_source" => "trial judge")
    end

    it "never lets an evaluation, or another journal under the same id, change what the trial judge said" do
      judged = trial_journal(File.join(dir, "trial"))
      ledger.fold(judged)
      copy = File.join(dir, "copy.jsonl")
      File.write(copy, File.readlines(judged.path).reject { |line| line.include?("trial_record") }.join)
      ledger.fold(Agentic::ExecutionJournal.replay(path: copy), evaluation: evaluation("run-t00001" => true))

      expect(ledger.trials.first).to include("passed" => false, "verdict_source" => "trial judge")
      expect(ledger.conflicts).to contain_exactly(include("id" => ledger.trials.first["id"], "fields" => %w[failed passed verdict_source]))
    end

    it "lets a later fold change only a trial's verdict, keeping anything else as a conflict" do
      state = replay([[a, :failure]])
      ledger.fold(state)
      forged = Agentic::ExecutionJournal.new(path: File.join(dir, "forged.jsonl"))
      forged.record(:agent_built, task_id: state.attempts.first.task_id, signature: signature, composition: a.to_h, chosen_by: "default")
      forged.record(:task_succeeded, id: state.attempts.first.id, task_id: state.attempts.first.task_id, description: "Write", output: "ok")
      forged.record(:plan_completed, plan_id: "p", status: "completed")

      expect(ledger.fold(Agentic::ExecutionJournal.replay(path: forged.path), evaluation: evaluation(state.attempts.first.task_id => true))).to eq([])
      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 1, successes: 0, failures: 1)
      expect(ledger.conflicts).to contain_exactly(include("id" => state.attempts.first.id, "fields" => include("completed", "truncated")))
    end

    it "charges a trial to the composition the journal recorded, not to the id it claims" do
      path = File.join(dir, "claims.jsonl")
      journal = Agentic::ExecutionJournal.new(path: path)
      journal.record(:agent_built, task_id: "t", signature: signature, composition_id: b.id, composition: a.to_h, chosen_by: "default")
      journal.record(:task_succeeded, task_id: "t", description: "d", output: "ok")
      journal.record(:plan_completed, plan_id: "p", status: "completed")
      ledger.fold(Agentic::ExecutionJournal.replay(path: path))

      expect(ledger.trials.first).to include("composition_id" => a.id, "claimed_composition_id" => b.id)
      expect(ledger.lookup(signature).entries.keys).to eq([a.id])
    end

    it "counts a reply cut off by the output limit as a failure, whatever an evaluation says" do
      path = File.join(dir, "cut.jsonl")
      journal = Agentic::ExecutionJournal.new(path: path)
      journal.record(:agent_built, task_id: "t", signature: signature, composition_id: a.id, composition: a.to_h, chosen_by: "default", reason: "r")
      journal.record(:task_succeeded, task_id: "t", description: "d", output: "4 and", completed: false, truncated: true, finish_reason: "max_tokens")
      journal.record(:plan_completed, plan_id: "p", status: "completed")

      ledger.fold(Agentic::ExecutionJournal.replay(path: path), evaluation: evaluation("t" => true))

      expect(ledger.trials.first).to include("completed" => false, "truncated" => true, "passed" => false, "finish_reason" => "max_tokens")
      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 1, failures: 1, truncated: 1)
    end
  end

  describe "promotion" do
    it "needs a verdict: a tally of passes never promotes" do
      state = replay([[b, :success], [b, :success]])
      ledger.fold(state, evaluation: evaluation(state.attempts.to_h { |at| [at.task_id, true] }))

      expect(ledger.lookup(signature)).to have_attributes(promoted_id: nil, promoted: nil)
    end

    # A trial run in which b passes all 8 tasks and a none: its verdict
    # is derivable, and says promote
    def evidence!(results = {a => [false] * 8, b => [true] * 8})
      trial_run!(ledger, dir: dir, signature: signature, results: results).first
    end

    it "recommends a verdict's candidate, promotes it once a person approves, and keeps the verdict apart from the totals" do
      plan = evidence!
      verdict = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan)

      standing = ledger.lookup(signature)
      expect(verdict).to have_attributes(valid: true, outcome: "promote")
      expect(standing.recommendation).to eq(verdict)
      expect(standing.promoted_id).to be_nil # a verdict only recommends (ADR-027 Phase 2)

      approve!(ledger, signature: signature, candidate: b)
      standing = ledger.lookup(signature)
      expect(standing).to have_attributes(promoted_id: b.id, promoted_at: verdict.decided_at)
      expect(standing.verdicts.map(&:id)).to eq([verdict.id])
      expect(standing[b.id].record).to eq("8/8")
    end

    it "counts a verdict only when its judge is listed in the configuration" do
      plan = evidence!
      verdict = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan)
      Agentic.configuration.judges = [LedgerHelpers::JUDGE.merge("name" => "another judge")]

      expect(verdict.valid).to be(true)
      expect(ledger.lookup(signature).recommendation).to be_nil
      expect { approve!(ledger, signature: signature, candidate: b) }.to raise_error(ArgumentError, /no valid, unexpired promote/)
    end

    it "takes an expired verdict as unknown, and promotes nothing on it" do
      plan = evidence!
      verdict = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, validity: {"expires_at" => "2001-01-01T00:00:00Z"})

      expect(verdict.status).to eq("unknown")
      expect(ledger.lookup(signature).recommendation).to be_nil
    end

    it "sets the id and decided_at itself, and needs an expiry, a candidate and a signature" do
      plan = evidence!
      first = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan)
      verdict = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, id: first.id, decided_at: "9999-01-01T00:00:00.000Z")

      expect(verdict.id).not_to eq(first.id)
      expect(ledger.lookup(signature).verdicts.size).to eq(2)
      expect(Time.iso8601(verdict.decided_at)).to be_within(60).of(Time.now)
      expect { promote!(ledger, signature: signature, candidate: b, validity: {}) }.to raise_error(ArgumentError, /expires_at/)
      expect { promote!(ledger, signature: signature, candidate: b, validity: validity.merge("uses" => 3)) }.to raise_error(ArgumentError, /uses/)
      expect { promote!(ledger, signature: "", candidate: b) }.to raise_error(ArgumentError, /signature/)
    end

    it "invalidates a verdict whose plan the ledger doesn't hold, or holds only after its first trial" do
      evidence!
      unrecorded = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.2, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      missing = promote!(ledger, signature: signature, candidate: b, current: a, plan: unrecorded)
      late = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.3, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      ledger.record_plan(late)
      postdated = promote!(ledger, signature: signature, candidate: b, current: a, plan: late)

      expect(missing.invalid_reasons).to eq(["its plan is not in the ledger", "its plan isn't the one its run wrote"])
      expect(postdated).to have_attributes(valid: false, outcome: "inconclusive", invalid_reasons: ["its plan was written after its first trial", "its plan isn't the one its run wrote"])
      expect(postdated.statistics).to include("test_outcome" => "promote")
    end

    it "invalidates a verdict on missing, foreign, other-slot or unjudged trials, or none" do
      plan = evidence!
      ledger.fold(replay([[b, :success]]))
      runtime = ledger.trials.find { |t| t["case"].nil? }["id"]
      trial = ledger.trials.find { |t| t["composition_id"] == b.id && t["case"] }["id"]

      none = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, trials: [])
      missing = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, trials: [trial, "nope"])
      unjudged = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, trials: [trial, runtime])
      other_slot = promote!(ledger, signature: "other:slot", candidate: b, current: a, plan: plan, trials: [trial])

      expect(none.invalid_reasons).to include("it cites no trials", "none of its trials ran the candidate")
      expect(missing.invalid_reasons).to include("1 of its trials are not in the ledger")
      expect(unjudged.invalid_reasons).to include("1 of its trials were not judged")
      expect(other_slot.invalid_reasons).to include("1 of its trials are from another slot")
      expect(ledger.lookup(signature).recommendation).to be_nil
    end

    it "derives the outcome from the cited trials under the plan's rule, and needs the planned sample" do
      plan = evidence!
      trials = ledger.trials(signature: signature)
      wrong = promote!(ledger, signature: signature, candidate: a, current: b, plan: plan)
      short = promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, trials: trials.first(9).map { |t| t["id"] })
      no_current = promote!(ledger, signature: signature, candidate: b, plan: plan)

      expect(wrong.invalid_reasons).to include("its outcome (promote) isn't what its plan's rule gives on its trials (reject)")
      expect(short.invalid_reasons).to include("it cites 9 trials; its plan needs 16")
      expect(no_current.invalid_reasons).to include("it names no current composition")
    end

    it "lets the latest valid verdict per candidate decide: a later reject revokes an approved promote" do
      plan = evidence!
      promote!(ledger, signature: signature, candidate: b, current: a, plan: plan)
      approve!(ledger, signature: signature, candidate: b)
      expect(ledger.lookup(signature).promoted_id).to eq(b.id)

      promote!(ledger, signature: signature, candidate: b, current: a, plan: plan, trials: []) # invalid: decides nothing
      expect(ledger.lookup(signature).promoted_id).to eq(b.id)

      ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", signature: signature, candidate: b.id,
        current: a.id, trials: ledger.trials(signature: signature).map { |t| t["id"] }, validity: validity,
        judge: LedgerHelpers::JUDGE, model: model_identity(b), valid: false, invalid_reasons: ["at a ceiling"]))
      expect(ledger.lookup(signature).promoted_id).to eq(b.id) # an invalid verdict decides nothing either

      Agentic.configuration.judges = [LedgerHelpers::JUDGE, LedgerHelpers::JUDGE.merge("name" => "second")]
      second = LedgerHelpers::JUDGE.merge("name" => "second")
      ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "inconclusive", signature: signature, candidate: b.id,
        current: a.id, trials: ledger.trials(signature: signature).map { |t| t["id"] }, validity: validity,
        judge: second, model: model_identity(b), valid: false, invalid_reasons: ["budget"]))
      expect(ledger.lookup(signature).promoted_id).to eq(b.id)
    end
  end

  describe "a pre-0.6 ledger" do
    it "is kept as legacy, unjudged evidence: never counted, and cleared by reset" do
      old = {"format" => 1, "folded_plans" => ["p"], "signatures" => {signature => {"compositions" => {a.id => {"runs" => 9, "successes" => 9}},
                                                                                    "promoted" => {"composition_id" => a.id}}}}
      File.write(ledger_path, JSON.generate(old))

      expect(ledger.lookup(signature)).to be_nil
      ledger.fold(replay([[a, :failure]]))
      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 1, successes: 0)
      expect(ledger.lookup(signature).promoted_id).to be_nil
      expect(ledger.legacy).to eq(old)

      ledger.reset!
      expect(ledger.legacy).to be_nil
    end
  end

  describe "the file" do
    it "is plain JSON of trial records, written by rename, with no temp file left behind" do
      ledger.fold(replay([[a, :success]]))

      data = JSON.parse(File.read(ledger_path))
      expect(data).to include("format" => 2)
      expect(data["trials"].values.first).to include("composition_id" => a.id, "signature" => signature, "passed" => nil)
      expect(data["compositions"][a.id]).to eq(JSON.parse(JSON.generate(a.to_h)))
      expect(Dir.children(dir).grep(/\.tmp\z/)).to be_empty
    end

    it "replaces the file atomically rather than rewriting it in place" do
      ledger.fold(replay([[a, :success]]))
      inode = File.stat(ledger_path).ino

      ledger.fold(replay([[a, :success]]))

      expect(File.stat(ledger_path).ino).not_to eq(inode)
    end

    it "loses no runs when processes fold at the same time" do
      states = Array.new(4) { replay([[a, :failure]]) }
      pids = states.map do |state|
        fork do
          described_class.new(path: ledger_path).fold(state)
          exit!(0)
        end
      end
      pids.each { |pid| Process.wait(pid) }

      expect(ledger.lookup(signature)[a.id].runs).to eq(4)
    end

    it "raises a named error for a damaged file and leaves it alone" do
      File.write(ledger_path, "{not json")

      expect { ledger.lookup(signature) }.to raise_error(Agentic::Errors::LedgerDamagedError, /ledger reset/)
      expect(File.read(ledger_path)).to eq("{not json")
    end
  end

  describe "#forget and #reset!" do
    it "forgets one signature, which a refold of an old journal doesn't bring back" do
      state = replay([[a, :success]])
      ledger.fold(state)

      expect(ledger.forget(signature)).to be true
      expect(ledger.forget(signature)).to be false
      ledger.fold(state)
      expect(ledger.lookup(signature)).to be_nil
    end

    it "resets everything" do
      ledger.fold(replay([[a, :success]]))
      ledger.reset!

      expect(ledger.signatures).to be_empty
      expect(ledger.trials).to be_empty
    end
  end

  describe ".resolve" do
    around do |example|
      saved = ENV.delete("AGENTIC_LEDGER")
      example.run
    ensure
      saved ? ENV["AGENTIC_LEDGER"] = saved : ENV.delete("AGENTIC_LEDGER")
    end

    it "is off for false or AGENTIC_LEDGER=off, the default ledger otherwise" do
      expect(described_class.resolve(false)).to be_nil
      expect(described_class.resolve(ledger)).to be(ledger)
      expect(described_class.resolve(true).path).to eq(described_class.default_path)

      ENV["AGENTIC_LEDGER"] = "OFF"
      expect(described_class.resolve(ledger)).to be_nil
    end

    it "defaults to ledger.json beside the agent store" do
      configuration = instance_double(Agentic::LegacyConfiguration, agent_store_path: "/x/.agentic/agents")

      expect(described_class.default_path(configuration)).to eq("/x/.agentic/ledger.json")
    end
  end
end
