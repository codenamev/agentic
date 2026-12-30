# frozen_string_literal: true

require_relative "semantics_spec"

RSpec.describe "review3: underpowered" do
  include LedgerHelpers
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r3six") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end
  before { allow(Agentic::Capabilities).to receive(:register_standard_capabilities) }

  it "6 tasks, alpha 0.05, --underpowered: a valid, approvable promote" do
    stub_model { |body| (body["model"] == "test-model-b") ? "ok" : "no" }
    tasks = (1..6).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
    m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "instructions" => "Answer.", "model" => "test-model", "provider" => "openai", "settings" => {"temperature" => 0}},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}])
    r = runner(suite: suite(tasks: tasks), matrix: m, ledger: ledger, fold: true).run
    Agentic.configuration.judges = [r.verdict.judge]
    a = ledger.approve(r.verdict.signature, r.verdict.candidate, by: "ops")
    plan = ledger.to_h["plans"].values.first
    puts "\nR3_SIX #{JSON.generate(outcome: r.verdict.outcome, valid: r.verdict.valid, p: r.verdict.statistics["p_value"], mde: r.power["main"].round(3), underpowered: r.power["underpowered"], plan_knows_underpowered: plan.to_s.include?("underpowered"), approved: !a.nil?)}"
  ensure
    Agentic.configuration.judges = []
  end
end
