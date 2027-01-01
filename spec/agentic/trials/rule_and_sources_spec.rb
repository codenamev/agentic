# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../../support/ledger_helpers"
require_relative "../../support/trials_helpers"

# What the redesigned E7 needs from the trial runner (#171, items 1 and 4):
# a rule that accepts a gain significantly above zero, and tasks grouped by
# their source.
RSpec.describe "Trial decision rule and task sources (#171)" do
  include LedgerHelpers
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("agentic-rule") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  before { allow(Agentic::Capabilities).to receive(:register_standard_capabilities) }

  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(@trial_dir, "ledger.json")) }
  let(:conditions) { %w[a b].map { |id| Agentic::Trials::Design::Condition.new(id: id, levels: {}) } }

  # Records where b beats a by gains[i] of 10 runs on task i; sources names each task's
  def records(gains, sources: nil)
    gains.flat_map.with_index do |gain, t|
      {"a" => 4, "b" => 4 + gain}.flat_map do |id, passes|
        Array.new(10) { |run| {"condition_id" => id, "task_id" => "t#{t}", "source" => sources&.at(t), "passed" => run < passes}.compact }
      end
    end
  end

  # gains per task, or records
  def judge(rows, **options)
    rows = records(rows) if rows.first.is_a?(Integer)
    Agentic::Trials::Statistics.new(rows, conditions: conditions, factors: [], seed: 1, resamples: 200)
      .verdict(current: "a", candidate: "b", min_gain: 0.1, **options)
  end

  describe "the significant rule" do
    let(:small) { Array.new(40) { |i| (i < 30) ? 1 : 0 } } # 7.5 points, far from chance

    it "accepts a gain significantly above zero, and reports the minimum gain apart" do
      expect(judge(small)["outcome"]).to eq("reject") # the default rule: short of 10 points
      expect(judge(small, rule: "significant")).to include("outcome" => "promote", "reaches_min_gain" => false)
      expect(judge(Array.new(40, 2), rule: "significant")).to include("outcome" => "promote", "reaches_min_gain" => true)
    end

    it "rejects only harm, and otherwise can't tell" do
      expect(judge(small.map(&:-@), rule: "significant")["outcome"]).to eq("reject")
      expect(judge(Array.new(40) { |i| i.even? ? 1 : -1 }, rule: "significant")["outcome"]).to eq("inconclusive")
    end

    it "is a name the matrix knows: any other is refused, not read as the default" do
      verdict = {design: {"type" => "verdict"}}
      expect { matrix(**verdict, "decision" => {"min_gain" => 0.1, "rule" => "signifcant"}) }.to raise_error(Agentic::Errors::TrialRefusedError, /decision.rule must be one of default, significant/)
      expect(matrix(**verdict, "decision" => {"min_gain" => 0.1, "rule" => "significant"}).decision["rule"]).to eq("significant")
    end
  end

  describe "task sources" do
    # Five tasks from each of eight sources: two sources carry all the gain
    let(:sources) { Array.new(40) { |i| "s#{i / 5}" } }
    let(:clustered) { Array.new(40) { |i| (i < 10) ? 4 : 0 } }

    it "tests whole sources, since tasks from one source aren't separate evidence" do
      alone = judge(clustered)
      grouped = judge(records(clustered, sources: sources))

      expect(alone).to include("outcome" => "promote", "test" => "sign-flip permutation")
      expect(grouped).to include("outcome" => "inconclusive", "sources" => 8, "test" => "sign-flip permutation by source")
      expect(grouped["p_value"]).to eq(0.5) # two sources: 2 of 4 sign patterns
      expect(grouped["se"]).to be > alone["se"]
    end

    it "keeps McNemar for single runs only when no source repeats" do
      single = records([6] * 6).group_by { |r| r.values_at("condition_id", "task_id") }.map { |_, runs| runs.last }

      expect(judge(single)["test"]).to eq("exact McNemar")
      expect(judge(single.map { |r| r.merge("source" => "s#{r["task_id"][1].to_i / 2}") })["test"]).to eq("sign-flip permutation by source")
    end

    it "widens the pass rates' intervals, which resample whole sources" do
      width = ->(rows) do
        low, high = Agentic::Trials::Statistics.new(rows, conditions: conditions, factors: [], seed: 1).per_condition["b"]["ci"]
        high - low
      end

      expect(width.call(records(clustered, sources: sources))).to be > 1.5 * width.call(records(clustered))
    end

    def task_list(count, per_source:, **extra)
      (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "source" => "s#{(i - 1) / per_source}", "assertions" => [{"type" => "contains", "value" => "ok"}]}.merge(extra) }
    end

    it "refuses more than five tasks from one source, unless the suite sets another limit" do
      expect { suite(tasks: task_list(6, per_source: 6)) }.to raise_error(Agentic::Errors::TrialRefusedError, /source s0 has 6 tasks, more than 5 \(max_tasks_per_source\)/)
      expect { suite(tasks: task_list(5, per_source: 5)) }.not_to raise_error
      expect { suite(:tasks => task_list(6, per_source: 6), "max_tasks_per_source" => 6) }.not_to raise_error
      expect { suite(:tasks => task_list(2, per_source: 1), "max_tasks_per_source" => 0) }.to raise_error(Agentic::Errors::TrialRefusedError, /max_tasks_per_source/)
    end

    it "refuses a suite that names some sources, or splits one between screening and held-out tasks" do
      some = task_list(3, per_source: 1).tap { |tasks| tasks.last.delete("source") }
      split = task_list(4, per_source: 2).tap { |tasks| tasks[1]["held_out"] = true }

      expect { suite(tasks: some) }.to raise_error(Agentic::Errors::TrialRefusedError, /t3 names? no source/)
      expect { suite(tasks: split) }.to raise_error(Agentic::Errors::TrialRefusedError, /source s0 has held-out and other tasks/)
    end
  end

  describe "a run with both, folded" do
    # The candidate passes every task of two sources more than the current version
    def run(rule: "significant", io: StringIO.new, **options)
      tasks = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "source" => "s#{(i - 1) / 2}", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
      stub_model { |body| (body["model"] == "test-model-b" && body.to_s[/Task (\d+)\?/, 1].to_i <= 16) ? "ok" : "no" }
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "rule" => rule}, "ceiling" => 1, "floor" => 0,
        "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}])
      runner(suite: suite(tasks: tasks), matrix: m, ledger: ledger, fold: true, io: io, **options).run
    end

    it "records each trial's source, writes the rule into the plan, and gets the same verdict from the ledger" do
      allow_small_trials!
      Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true, rules: %w[default significant]}
      io = StringIO.new
      result = run(io: io)
      plan = JSON.parse(File.read(File.join(result.dir, "plan.json")))

      expect(result.verdict).to have_attributes(valid: true, outcome: "promote")
      expect(result.verdict.statistics).to include("sources" => 10, "rule" => "significant", "reaches_min_gain" => true)
      expect(plan["decision_rule"]).to include("rule" => "significant", "test" => include("by source"))
      expect(plan["sample_size"]).to include("sources" => 10)
      expect(ledger.trials.map { |t| t["source"] }.uniq.size).to eq(10)
      expect(io.string).to include("20 tasks from 10 sources")
    end

    it "counts only once a person allows the rule" do
      allow_small_trials!

      expect(run.verdict).to have_attributes(valid: false, invalid_reasons: include(/rule \(significant\) isn't one of default/))
    end

    it "is refused by the ledger when a verdict ignores its sources" do
      allow_small_trials!
      a, b = %w[a b].map { |model| Agentic::Composition.new(model: model) }
      wins = Array.new(8) { |i| i < 6 }
      plan, ids = trial_run!(ledger, dir: @trial_dir, signature: "s:x", results: {a => [false] * 8, b => wins}, sources: %w[s0 s0 s0 s1 s1 s1 s2 s2])
      verdict = promote!(ledger, signature: "s:x", candidate: b, current: a, plan: plan, trials: ids)

      expect(verdict.invalid_reasons.join).to include("its outcome (promote) isn't what its plan's rule gives on its trials (inconclusive)")
    end
  end
end
