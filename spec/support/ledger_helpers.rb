# frozen_string_literal: true

# Verdict sources and verdicts for ledger specs (ADR-027): a hand-built
# evaluation report (RubyLLM::Evaluation's assertions need minitest, which
# this bundle doesn't carry; the ledger reads only report.trials,
# trial.test_case and trial.passed?), and a promote verdict on the trials
# the ledger holds.
module LedgerHelpers
  # An evaluation report
  Report = Struct.new(:trials)

  # One judged case
  Trial = Struct.new(:test_case, :passed) do
    # @return [Boolean]
    def passed?
      passed == true
    end
  end

  # The case a Trial judged
  Case = Struct.new(:name, :metadata)

  # @param verdicts [Hash{String=>Boolean, Array<Boolean>}] task id => passed (one per repetition)
  # @return [Report]
  def evaluation(verdicts)
    Report.new(verdicts.flat_map do |task_id, passes|
      Array(passes).map { |passed| Trial.new(Case.new("case-#{task_id}", {"task_id" => task_id}), passed) }
    end)
  end

  # Records a promote verdict for candidate, resting on the signature's trials
  # @return [Agentic::Verdict] as recorded
  def promote!(ledger, signature:, candidate:, current: nil, outcome: "promote", **options)
    plan = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
    ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: outcome, signature: signature,
      candidate: candidate.id, current: current&.id, trials: ledger.trials(signature: signature).map { |t| t["id"] }, **options))
  end
end
