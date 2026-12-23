# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

# Every expected number here is worked out by hand in the comments
RSpec.describe Agentic::Trials::Statistics do
  include TrialsHelpers

  def records(table)
    table.flat_map do |cid, outcomes|
      outcomes.flat_map do |task, passes|
        Array(passes).map { |passed| {"condition_id" => cid, "task_id" => task, "passed" => passed} }
      end
    end
  end

  context "with a 2x2 factorial over two tasks, one run each" do
    let(:m) do
      matrix(factors: %w[a b].map { |n| {"name" => n, "levels" => [{"name" => "off"}, {"name" => "on"}]} })
    end
    let(:conditions) { Agentic::Trials::Design.conditions(m) } # c01 off/off, c02 off/on, c03 on/off, c04 on/on
    # c01 0/2, c02 1/2, c03 1/2, c04 2/2
    let(:table) do
      {"c01" => {"t1" => false, "t2" => false}, "c02" => {"t1" => true, "t2" => false},
       "c03" => {"t1" => true, "t2" => false}, "c04" => {"t1" => true, "t2" => true}}
    end
    let(:stats) { described_class.new(records(table), conditions: conditions, factors: m.factors, seed: 3) }

    it "reports pass rates with task-resampled intervals" do
      rates = stats.per_condition

      expect(rates["c04"]).to include("runs" => 2, "passes" => 2, "pass_rate" => 1.0, "ci" => [1.0, 1.0])
      # c02 passes t1 and fails t2: resampled rates are 0, 0.5 or 1
      expect(rates["c02"]["pass_rate"]).to eq(0.5)
      expect(rates["c02"]["ci"]).to eq([0.0, 1.0])
    end

    it "is reproducible from the seed" do
      again = described_class.new(records(table), conditions: conditions, factors: m.factors, seed: 3)

      expect(again.effects).to eq(stats.effects)
    end

    it "estimates main effects in points and log-odds" do
      a = stats.effects["main"].find { |e| e["factor"] == "a" }

      # a=on pools c03+c04 = 3/4, a=off pools c01+c02 = 1/4
      expect(a["points"]["estimate"]).to be_within(1e-12).of(0.5)
      # logit((3+0.5)/(1+0.5)) - logit((1+0.5)/(3+0.5)) = 2 ln(7/3)
      expect(a["log_odds"]["estimate"]).to be_within(1e-12).of(2 * Math.log(7.0 / 3))
      expect(a["points"]["ci"].size).to eq(2)
    end

    it "estimates the pairwise interaction as a difference of differences" do
      ab = stats.effects["interactions"].first

      # (1 - 0.5) - (0.5 - 0) = 0; logits ln5 - 0 - 0 + (-ln5) = 0
      expect(ab["factors"]).to eq(%w[a b])
      expect(ab["points"]["estimate"]).to be_within(1e-12).of(0.0)
      expect(ab["log_odds"]["estimate"]).to be_within(1e-12).of(0.0)
    end

    it "compares models by leave-one-assembly-out error, with a dominant-part baseline" do
      comparison = stats.model_comparison

      # rates 0, .5, .5, 1 are exactly additive; three points fit three parameters
      expect(comparison["additive"]).to be_within(1e-9).of(0.0)
      # four parameters can't be fit from three conditions
      expect(comparison["pairwise"]).to be_nil
      # a alone: each held-out prediction is off by 0.5
      expect(comparison["dominant_factor"]).to eq("a")
      expect(comparison["dominant_only"]).to be_within(1e-9).of(0.5)
    end
  end

  describe "#verdict" do
    let(:m) { matrix(design: {"type" => "verdict"}, decision: {"min_gain" => 0.1}) }
    let(:conditions) { Agentic::Trials::Design.conditions(m) }

    def verdict(table)
      described_class.new(records(table), conditions: conditions, factors: m.factors, seed: 1)
        .verdict(current: "c01", candidate: "c02", min_gain: 0.1)
    end

    it "averages per-task differences and runs an exact sign-flip test" do
      # two runs per task; current 0, .5, 0, .5 and candidate .5, 1, .5, 0
      result = verdict(
        "c01" => {"t1" => [false, false], "t2" => [true, false], "t3" => [false, false], "t4" => [true, false]},
        "c02" => {"t1" => [true, false], "t2" => [true, true], "t3" => [true, false], "t4" => [false, false]}
      )

      # d = .5, .5, .5, -.5: mean .25, sample SD .5, SE .25
      expect(result["mean_difference"]).to be_within(1e-12).of(0.25)
      expect(result["sd"]).to be_within(1e-12).of(0.5)
      expect(result["se"]).to be_within(1e-12).of(0.25)
      # |sum| >= 1 in 10 of the 16 sign patterns
      expect(result["test"]).to eq("sign-flip permutation")
      expect(result["p_value"]).to eq(0.625)
      expect(result["difficulty_correlation"]).to be_within(1e-12).of(0.0)
      expect(result["outcome"]).to eq("inconclusive")
    end

    it "uses an exact McNemar test at one run per task, and promotes a clear gain" do
      # 1 task lost, 9 gained, 2 passed by both
      current = {"l1" => true}.merge((1..9).to_h { |i| ["g#{i}", false] }).merge("b1" => true, "b2" => true)
      candidate = {"l1" => false}.merge((1..9).to_h { |i| ["g#{i}", true] }).merge("b1" => true, "b2" => true)
      result = verdict("c01" => current, "c02" => candidate)

      # 2 * (C(10,0) + C(10,1)) / 2^10 = 22/1024
      expect(result["test"]).to eq("exact McNemar")
      expect(result["p_value"]).to eq(0.021484375)
      expect(result["outcome"]).to eq("promote")
    end

    it "rejects a change that clearly hurts" do
      result = verdict("c01" => (1..10).to_h { |i| ["t#{i}", true] }, "c02" => (1..10).to_h { |i| ["t#{i}", false] })

      expect(result["p_value"]).to eq(2.0 / 1024)
      expect(result["outcome"]).to eq("reject")
    end
  end

  describe ".mcnemar" do
    it "matches known exact values" do
      expect(described_class.mcnemar(0, 5)).to eq(0.0625)
      expect(described_class.mcnemar(3, 3)).to eq(1.0)
      expect(described_class.mcnemar(0, 0)).to eq(1.0)
    end
  end

  describe ".decide" do
    it "keeps inconclusive as its own outcome" do
      expect(described_class.decide(0.12, 0.30, 0.01, 0.1, 0.05)).to eq("promote")
      expect(described_class.decide(0.05, 0.30, 0.01, 0.1, 0.05)).to eq("inconclusive")
      expect(described_class.decide(0.02, 0.08, 0.40, 0.1, 0.05)).to eq("reject")
      expect(described_class.decide(-0.2, 0.0, 0.01, 0.1, 0.05)).to eq("reject")
    end
  end

  it "counts a completed run without a judge's pass as not passed" do
    m = matrix
    conditions = Agentic::Trials::Design.conditions(m)
    rows = [{"condition_id" => "c01", "task_id" => "t", "passed" => false, "completed" => true},
      {"condition_id" => "c01", "task_id" => "t", "passed" => true}]

    expect(described_class.new(rows, conditions: conditions, factors: m.factors, seed: 1).per_condition["c01"]["pass_rate"]).to eq(0.5)
  end
end
