# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

RSpec.describe Agentic::Trials::Power do
  include TrialsHelpers

  it "reproduces ADR-026's run counts at a 50% pass rate" do
    # 5-point main effect: about 3,140 runs; 5-point interaction: about 12,560
    expect(described_class.factorial([2], runs: 3140, baseline: 0.5)["main"]).to be_within(0.0005).of(0.05)
    expect(described_class.factorial([2, 2], runs: 12_560, baseline: 0.5)["interaction"]).to be_within(0.0005).of(0.05)
  end

  it "reproduces E1's interaction resolution at 1,280 runs (about 16 points unpaired)" do
    expect(described_class.factorial([2] * 6, runs: 1280, baseline: 0.5)["interaction"]).to be_within(0.005).of(0.157)
  end

  it "sizes a verdict with the planning formula of #155" do
    # 7.85 * 0.39^2 / 0.1^2 * 1.33 = 158.8 -> 159, about 160 x 3 for 10 points without a pilot
    expect(described_class.tasks_needed(0.39, 0.10)).to eq(159)
    expect(described_class.verdict(tasks: 159, sd: 0.39)["main"]).to be_within(0.001).of(0.10)
  end

  it "flags a design whose detectable effect is larger than the declared one" do
    m = matrix(effect_of_interest: {"main" => 0.05, "interaction" => 0.1})
    report = described_class.check(m, conditions: Agentic::Trials::Design.conditions(m), tasks: 2, repetitions: 1)

    expect(report["underpowered"]).to be(true)
    expect(report["reasons"].first).to match(/main effect is \d+\.\d points, larger than the declared 5\.0/)
    expect(report["reasons"].last).to match(/interaction is not estimable/)
  end

  it "flags a design that declares no effect of interest" do
    m = matrix(effect_of_interest: nil)
    report = described_class.check(m, conditions: Agentic::Trials::Design.conditions(m), tasks: 400, repetitions: 10)

    expect(report["reasons"]).to eq(["no effect of interest declared (effect_of_interest or decision.min_gain)"])
  end
end
