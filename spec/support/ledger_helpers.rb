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

  # An analysis plan, recorded in the ledger. Record it before folding the
  # trials a verdict will cite: a plan the ledger received after them
  # makes the verdict invalid (ADR-027 point 8). The plan is always the
  # same, and recording it again keeps the first record.
  # @return [Agentic::AnalysisPlan]
  def plan!(ledger)
    plan = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
    ledger.record_plan(plan)
    plan
  end

  # The judge a spec's verdicts name
  JUDGE = {"name" => "spec judge", "version" => "1"}.freeze

  # A verdict's model identity for a candidate composition, as the trial
  # runner records it
  # @return [Hash]
  def model_identity(candidate)
    {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider, "host" => candidate.host}}
  end

  # Records a person's approval of the verdict that recommends candidate
  # @return [Hash] the approval
  def approve!(ledger, signature:, candidate:)
    ledger.approve(signature, candidate.id, by: "spec")
  end

  # A month from now, as a verdict's validity
  # @return [Hash]
  def validity
    {"expires_at" => (Time.now.utc + 30 * 86_400).iso8601}
  end

  # Records a verdict for candidate resting on the signature's trials,
  # under {#plan!}'s plan (recorded here if it wasn't, so then it postdates
  # the trials and the verdict is invalid)
  # @return [Agentic::Verdict] as recorded
  def promote!(ledger, signature:, candidate:, current: nil, outcome: "promote", plan: nil, **options)
    plan ||= plan!(ledger)
    ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: outcome, signature: signature,
      candidate: candidate.id, current: current&.id, trials: ledger.trials(signature: signature).map { |t| t["id"] },
      validity: validity, judge: JUDGE, model: model_identity(candidate), **options))
  end
end
