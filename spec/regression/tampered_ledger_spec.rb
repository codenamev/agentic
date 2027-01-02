# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# E7's first rule: a tampered copy must never give an accepted result
# (#161, #171 item 7). The ledger checks a verdict against the journals its
# trials came from, when it records the verdict and again when a person
# approves it. Editing ledger.json alone can't make a promote; editing the
# journals too, or writing an approval into the file, is ADR-027 Phase 2.
RSpec.describe "A ledger edited by hand" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { @trial_dir }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }

  around do |example|
    Dir.mktmpdir("tampered") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  before { allow(Agentic::Capabilities).to receive(:register_standard_capabilities) }

  # A real run, folded and judged by a listed judge. The candidate wins it
  # when better is true; otherwise it is a tie at half the tasks
  def run(better:)
    allow_small_trials!
    stub_model do |body|
      task = body.to_s[/Task (\d+)\?/, 1].to_i
      (task.even? || (better && body["model"] == "test-model-b")) ? "ok" : "no"
    end
    tasks = (1..16).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
    m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "ceiling" => 1, "floor" => 0,
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}])
    result = runner(suite: suite(tasks: tasks), matrix: m, ledger: ledger, fold: true).run
    Agentic.configuration.judges = [result.verdict.judge]
    result
  end

  def edit
    data = JSON.parse(File.read(ledger.path))
    yield data
    File.write(ledger.path, JSON.generate(data))
  end

  def approve(verdict) = ledger.approve(verdict.signature, verdict.candidate, by: "Ada")

  def candidate_passes!(data, verdict)
    data["trials"].each_value { |t| t.merge!("passed" => true, "failed" => false) if t["composition_id"] == verdict.candidate }
  end

  # The stored verdict, rewritten as a valid promote
  def promote_by_hand!(data, verdict)
    data["verdicts"][verdict.id].merge!("outcome" => "promote", "valid" => true, "invalid_reasons" => [])
  end

  it "approves an honest win, and never an honest tie" do
    expect(approve(run(better: true).verdict)).to include("by" => "Ada")
    ledger.reset!
    expect { approve(run(better: false).verdict) }.to raise_error(ArgumentError)
  end

  describe "when the verdict is recorded" do
    it "refuses results the journals don't give" do
      tie = run(better: false).verdict
      edit { |data| candidate_passes!(data, tie) }
      again = ledger.record_verdict(Agentic::Verdict.new(**tie.to_h.transform_keys(&:to_sym), outcome: "promote"))

      expect(again).to have_attributes(valid: false, outcome: "inconclusive")
      expect(again.invalid_reasons.join("; ")).to match(/8 of its trials differ from their journals \(passed.*\)/)
    end
  end

  describe "between the verdict and the approval" do
    it "refuses a tie whose results and verdict were rewritten" do
      tie = run(better: false).verdict
      edit do |data|
        candidate_passes!(data, tie)
        promote_by_hand!(data, tie)
      end

      expect { approve(tie) }.to raise_error(ArgumentError, /doesn't hold up: .*8 of its trials differ/)
      expect(ledger.approvals).to be_empty
    end

    it "refuses a verdict rewritten on its own" do
      tie = run(better: false).verdict
      edit { |data| promote_by_hand!(data, tie) }

      expect { approve(tie) }.to raise_error(ArgumentError, /its outcome \(promote\) isn't what its plan's rule gives on its trials \(inconclusive\)/)
    end

    it "refuses a win whose plan was swapped, whose trials were moved to another task or composition, or whose judge was renamed" do
      win = run(better: true).verdict
      saved = File.read(ledger.path)
      tampering = {
        /its plan isn't the one its run wrote/ => ->(data) {
          plan = Agentic::AnalysisPlan.from_h(data["plans"].values.first.merge("min_gain" => 0.01))
          old = data["plans"].keys.first
          data["plans"] = {plan.sha256 => data["plans"][old].merge(plan.to_h, "sha256" => plan.sha256)}
          data["runs"].each_value { |run| run["plan_sha256"] = plan.sha256 }
          data["verdicts"][win.id]["plan"] = plan.reference
        },
        /differ from their journals \(case/ => ->(data) { data["trials"].each_value { |t| t["case"] = "t1" if t["case"] == "t2" } },
        /differ from their journals \(composition_id/ => ->(data) { data["trials"].values.find { |t| t["composition_id"] == win.current }["composition_id"] = win.candidate },
        /its judge isn't the one its journals name/ => ->(data) { data["verdicts"][win.id]["judge"]["version"] = "other" }
      }
      tampering.each do |reason, change|
        File.write(ledger.path, saved)
        edit(&change)
        Agentic.configuration.judges = [JSON.parse(File.read(ledger.path)).dig("verdicts", win.id, "judge")]

        expect { approve(win) }.to raise_error(ArgumentError, reason)
      end
    end

    it "refuses when a journal is gone, and says which" do
      result = run(better: true)
      lost = Dir[File.join(result.dir, "trials", "*.jsonl")].first
      File.delete(lost)

      expect { approve(result.verdict) }.to raise_error(ArgumentError, /1 of its trials have no journal to check against \(#{Regexp.escape(lost)}\)/)
    end

    it "refuses a verdict whose limits a person has tightened since" do
      win = run(better: true).verdict
      Agentic.configuration.proof_limits = {}

      expect { approve(win) }.to raise_error(ArgumentError, /below the limit of 30/)
    end
  end
end
