# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Agentic::CompositionLedger do
  let(:dir) { Dir.mktmpdir("agentic_ledger") }
  let(:ledger_path) { File.join(dir, "ledger.json") }
  let(:ledger) { described_class.new(path: ledger_path) }
  let(:signature) { "writer:text_generation" }
  let(:a) { Agentic::Composition.new(capabilities: [{name: "text_generation", version: "1.0.0"}], model: "model-a") }
  let(:b) { a.with_model("model-b", nil) }

  after { FileUtils.remove_entry(dir) }

  # Writes one journal holding a plan per element of runs, each a list of
  # [composition, outcome] pairs, and replays it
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
        when :failure then journal.record(:task_failed, task_id: task_id, description: "Write", error: "boom", **extra)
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
    it "adds runs, outcomes, tokens and cost per composition under its signature" do
      ledger.fold(replay([[a, :failure], [b, :success]], cost: 0.25, tokens: 10))

      standing = ledger.lookup(signature)
      # The journal carries tokens on successes only
      expect(standing[a.id]).to have_attributes(runs: 1, successes: 0, failures: 1, tokens: nil, cost: 0.25)
      expect(standing[b.id]).to have_attributes(runs: 1, successes: 1, failures: 0, tokens: 10, cost: 0.25, record: "1/1")
      expect(standing[b.id].composition).to eq(b)
      expect(standing[b.id].score).to be_within(1e-9).of(2.0 / 3)
    end

    it "is idempotent by plan id" do
      state = replay([[a, :success]])

      expect(ledger.fold(state)).to eq(state.plans.keys)
      expect(ledger.fold(state)).to eq([])
      expect(ledger.lookup(signature)[a.id].runs).to eq(1)
      expect(ledger.folded?(state.plans.keys.first)).to be true
    end

    it "folds only the plans a growing journal adds" do
      ledger.fold(replay([[a, :success]], [[a, :failure]]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(runs: 2, successes: 1, failures: 1)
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
  end

  describe "promotion" do
    it "promotes the best composition once its score beats the untried prior" do
      ledger.fold(replay([[a, :failure]]))
      expect(ledger.lookup(signature).promoted).to be_nil

      ledger.fold(replay([[b, :success]]))
      standing = ledger.lookup(signature)
      expect(standing.promoted_id).to eq(b.id)
      expect(Time.iso8601(standing.promoted_at)).to be_within(5).of(Time.now)
    end

    it "keeps the incumbent on a tie and its promoted_at" do
      ledger.fold(replay([[b, :success]]))
      first = ledger.lookup(signature).promoted_at
      ledger.fold(replay([[a, :success]]))

      expect(ledger.lookup(signature)).to have_attributes(promoted_id: b.id, promoted_at: first)
    end

    it "moves to a better composition and drops one that falls to the prior" do
      ledger.fold(replay([[a, :success]]))
      ledger.fold(replay([[b, :success], [b, :success]]))
      expect(ledger.lookup(signature).promoted_id).to eq(b.id)

      ledger.fold(replay([[b, :failure], [b, :failure], [a, :failure]]))
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "waits for min_runs" do
      strict = described_class.new(path: ledger_path, min_runs: 2)
      strict.fold(replay([[b, :success]]))
      expect(strict.lookup(signature).promoted).to be_nil

      strict.fold(replay([[b, :success]]))
      expect(strict.lookup(signature).promoted_id).to eq(b.id)
    end

    it "refuses a min_runs below one" do
      expect { described_class.new(path: ledger_path, min_runs: 0) }.to raise_error(ArgumentError, /min_runs/)
    end
  end

  # Hand-built report doubles: RubyLLM::Evaluation's assertions need the
  # minitest gem, which this bundle doesn't carry, and `evaluator false`
  # without assertions leaves every trial :measured (never passed). The
  # ledger reads only report.trials, trial.test_case and trial.passed?.
  describe "evaluation override" do
    def report(verdicts)
      trials = verdicts.flat_map do |task_id, passes|
        Array(passes).map do |passed|
          test_case = RubyLLM::Evaluation::Case.new(name: "case-#{task_id}", inputs: {}, metadata: {"task_id" => task_id})
          instance_double(RubyLLM::Evaluation::Trial, test_case: test_case, passed?: passed)
        end
      end
      instance_double(RubyLLM::Evaluation::Report, trials: trials)
    end

    it "turns a success whose trial failed into a failure" do
      state = replay([[a, :success], [b, :success]])
      a_task, b_task = state.compositions.keys

      ledger.fold(state, evaluation: report(a_task => false, b_task => [true, true]))

      standing = ledger.lookup(signature)
      expect(standing[a.id]).to have_attributes(successes: 0, failures: 1, evaluated: 1)
      expect(standing[b.id]).to have_attributes(successes: 1, evaluated: 1)
      expect(standing.promoted_id).to eq(b.id)
    end

    it "needs every repetition to pass and keeps the plain outcome for tasks without trials" do
      state = replay([[a, :success], [b, :success]])
      a_task, = state.compositions.keys

      ledger.fold(state, evaluation: report(a_task => [true, false]))

      expect(ledger.lookup(signature)[a.id]).to have_attributes(successes: 0, failures: 1)
      expect(ledger.lookup(signature)[b.id]).to have_attributes(successes: 1, evaluated: 0)
    end

    it "names tasks by case name when metadata has no task_id" do
      state = replay([[a, :success]])
      task_id = state.compositions.keys.first
      trial = instance_double(RubyLLM::Evaluation::Trial,
        test_case: RubyLLM::Evaluation::Case.new(name: task_id, inputs: {}), passed?: false)

      ledger.fold(state, evaluation: instance_double(RubyLLM::Evaluation::Report, trials: [trial]))

      expect(ledger.lookup(signature)[a.id].failures).to eq(1)
    end
  end

  describe "the file" do
    it "is plain JSON written by rename, with no temp file left behind" do
      ledger.fold(replay([[a, :success]]))

      data = JSON.parse(File.read(ledger_path))
      expect(data).to include("format" => 1)
      expect(data.dig("signatures", signature, "compositions", a.id, "successes")).to eq(1)
      expect(Dir.children(dir).grep(/\.tmp\z/)).to be_empty
    end

    it "replaces the file atomically rather than rewriting it in place" do
      ledger.fold(replay([[a, :success]]))
      inode = File.stat(ledger_path).ino

      ledger.fold(replay([[a, :success]]))

      expect(File.stat(ledger_path).ino).not_to eq(inode)
    end

    it "loses no runs when processes fold at the same time" do
      states = Array.new(4) { replay([[a, :success]]) }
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
      expect(ledger.to_h["folded_plans"]).to be_empty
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
