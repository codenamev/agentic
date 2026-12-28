# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# ADR-027 points 4 and 8
RSpec.describe Agentic::Verdict do
  let(:plan) { Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {"alpha" => 0.05}, sample_size: {"tasks" => 10}, stopping_rule: "fixed") }

  it "is inconclusive when invalid, never a rejection, and keeps what the test said" do
    verdict = described_class.new(plan: plan.reference, outcome: "reject", trials: ["t1"], valid: false, invalid_reasons: ["at a ceiling"])

    expect(verdict).to have_attributes(outcome: "inconclusive", valid: false, invalid_reasons: ["at a ceiling"])
    expect(verdict.statistics["test_outcome"]).to eq("reject")
  end

  it "is unknown once expired, and promotes only while valid and unexpired" do
    promote = described_class.new(plan: plan.reference, outcome: "promote", trials: [], validity: {"expires_at" => "2030-01-01T00:00:00Z"})

    expect(promote.promotes?(Time.utc(2029))).to be true
    expect(promote.status(Time.utc(2031))).to eq("unknown")
    expect(promote.promotes?(Time.utc(2031))).to be false
    expect(promote.invalidate("late plan").promotes?(Time.utc(2029))).to be false
  end

  it "round-trips through a Hash" do
    verdict = described_class.new(plan: plan.reference, outcome: "promote", trials: ["t1"], candidate: "abc", signature: "s")

    expect(described_class.from_h(JSON.parse(JSON.generate(verdict.to_h)))).to eq(verdict)
  end

  it "refuses an unknown outcome" do
    expect { described_class.new(plan: {}, outcome: "maybe", trials: []) }.to raise_error(ArgumentError, /promote, reject, inconclusive/)
  end
end

RSpec.describe Agentic::AnalysisPlan do
  let(:plan) { described_class.new(comparison: {current: "c01"}, min_gain: 0.1, decision_rule: {rule: "default"}, sample_size: {tasks: 10}, stopping_rule: "fixed") }

  it "is hashed, and its reference names the hash and when it was written" do
    expect(plan.sha256).to match(/\A\h{64}\z/)
    expect(plan.reference).to eq("sha256" => plan.sha256, "created_at" => plan.created_at)
    expect(plan.comparison).to eq("current" => "c01")
  end

  it "refuses a plan file that doesn't match the hash it was recorded under" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "plan.json")
      plan.write(path)
      expect(described_class.read(path, expected_sha256: plan.sha256)).to eq(plan)

      File.write(path, File.read(path).sub("0.1", "0.05"))
      expect { described_class.read(path, expected_sha256: plan.sha256) }.to raise_error(ArgumentError, /hash mismatch/)

      # Rewritten with a fresh self-hash, it still isn't the recorded plan
      described_class.from_h(JSON.parse(File.read(path))).write(path)
      expect { described_class.read(path, expected_sha256: plan.sha256) }.to raise_error(ArgumentError, /hash mismatch/)
    end
  end
end
