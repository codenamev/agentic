# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

RSpec.describe Agentic::Trials::Design do
  include TrialsHelpers

  def two_level(*names)
    names.map { |n| {"name" => n, "levels" => [{"name" => "off"}, {"name" => "on"}]} }
  end

  describe ".conditions" do
    it "crosses every level of every factor in a full factorial" do
      factors = two_level("a") + [{"name" => "model", "levels" => [{"name" => "x"}, {"name" => "y"}, {"name" => "z"}]}]
      conditions = described_class.conditions(matrix(factors: factors))

      expect(conditions.size).to eq(6)
      expect(conditions.map(&:levels).uniq.size).to eq(6)
      expect(conditions.map(&:id)).to eq(%w[c01 c02 c03 c04 c05 c06])
    end

    it "builds a balanced half fraction whose last factor is the product of the others" do
      m = matrix(factors: two_level("a", "b", "c"), design: {"type" => "fractional"})
      conditions = described_class.conditions(m)
      code = ->(level) { (level == "on") ? 1 : -1 }

      expect(conditions.size).to eq(4)
      conditions.each { |c| expect(code[c.levels["c"]]).to eq(code[c.levels["a"]] * code[c.levels["b"]]) }
      %w[a b c].each { |f| expect(conditions.map { |c| c.levels[f] }.tally).to eq("off" => 2, "on" => 2) }
      expect(described_class.resolution(m)).to eq(3)
    end

    it "builds a 2^(6-1) fraction of resolution VI, clear for pairwise interactions" do
      m = matrix(factors: two_level(*%w[a b c d e f]), design: {"type" => "fractional"})

      expect(described_class.conditions(m).size).to eq(32)
      expect(described_class.resolution(m)).to eq(6)
    end

    it "follows declared generators for a quarter fraction" do
      m = matrix(factors: two_level(*%w[a b c d e]), design: {"type" => "fractional", "generators" => {"d" => %w[a b], "e" => %w[a c]}})

      expect(described_class.conditions(m).size).to eq(8)
      expect(described_class.resolution(m)).to eq(3)
    end

    it "refuses a fraction of factors with more than two levels" do
      factors = [{"name" => "m", "levels" => [{"name" => "x"}, {"name" => "y"}, {"name" => "z"}]}] + two_level("a")
      m = matrix(factors: factors, design: {"type" => "fractional"})

      expect { described_class.conditions(m) }.to raise_error(Agentic::Errors::TrialRefusedError, /two-level/)
    end

    it "offers leave-one-out: all on, then each factor off" do
      conditions = described_class.conditions(matrix(factors: two_level("a", "b"), design: {"type" => "leave_one_out"}))

      expect(conditions.map(&:levels)).to eq([{"a" => "on", "b" => "on"}, {"a" => "off", "b" => "on"}, {"a" => "on", "b" => "off"}])
    end

    it "adds the dominant part only condition when the design lacks it" do
      conditions = described_class.conditions(matrix(factors: two_level("a", "b"), design: {"type" => "leave_one_out", "dominant" => "a"}))

      expect(conditions.last.levels).to eq("a" => "on", "b" => "off")
    end
  end

  describe ".schedule" do
    let(:conditions) { described_class.conditions(matrix(factors: two_level("a", "b"))) }
    let(:tasks) { suite.tasks }

    it "runs every condition on every task the same number of times, in a seeded order" do
      runs = described_class.schedule(conditions, tasks, repetitions: 3, seed: 1)

      expect(runs.size).to eq(4 * 2 * 3)
      expect(runs.map { |r| [r.condition.id, r.task.id] }.tally.values.uniq).to eq([3])
      expect(described_class.schedule(conditions, tasks, repetitions: 3, seed: 1).map { |r| [r.condition.id, r.task.id, r.repetition] })
        .to eq(runs.map { |r| [r.condition.id, r.task.id, r.repetition] })
      expect(described_class.schedule(conditions, tasks, repetitions: 3, seed: 2).map { |r| r.condition.id })
        .not_to eq(runs.map { |r| r.condition.id })
    end

    it "interleaves a verdict: both versions of a task and repetition run back to back" do
      verdict = described_class.conditions(matrix(design: {"type" => "verdict"}, decision: {"min_gain" => 0.1}))
      runs = described_class.schedule(verdict, tasks, repetitions: 3, seed: 4, interleave: true)

      runs.each_slice(2) do |a, b|
        expect([a.task.id, a.repetition]).to eq([b.task.id, b.repetition])
        expect([a.condition.id, b.condition.id].sort).to eq(%w[c01 c02])
      end
    end
  end
end
