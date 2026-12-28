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

  # Folds a trial run's evidence into the ledger the way `trial --fold`
  # does, so a verdict on it can be derived (ADR-027 second pass X1): the
  # ledger records the plan first (with its sample and seed), then each
  # trial's journal is written under <dir>/<run id>/trials/ next to the
  # run's manifest.json and plan.json, with the judge's trial_record, and
  # folded. results maps each composition to its judged result per task
  # ("t1", "t2", ...); every composition runs every task once.
  # @return [Array(Agentic::AnalysisPlan, Array<String>)] the plan and the trial ids
  def trial_run!(ledger, dir:, signature:, results:, min_gain: 0.1, max_errors: 0.0, run_id: "run-#{SecureRandom.hex(3)}")
    tasks = results.values.first.size
    plan = Agentic::AnalysisPlan.new(comparison: {}, min_gain: min_gain,
      decision_rule: {"min_gain" => min_gain, "alpha" => 0.05, "max_errors" => max_errors}, stopping_rule: "fixed",
      sample_size: {"tasks" => tasks, "repetitions" => 1, "seed" => 7, "verdict_trials" => results.size * tasks})
    ledger.record_plan(plan)
    sleep 0.002 # the ledger's clock must move on before the trials arrive
    run = File.join(dir, run_id)
    FileUtils.mkdir_p(File.join(run, "trials"))
    plan.write(File.join(run, "plan.json"))
    File.write(File.join(run, "manifest.json"), JSON.generate("run_id" => run_id, "plan" => plan.reference))
    ids = []
    results.each do |composition, passes|
      passes.each_with_index do |passed, index|
        trial_id = format("%s-t%05d", run_id, ids.size + 1)
        journal = Agentic::ExecutionJournal.new(path: File.join(run, "trials", "#{trial_id}.jsonl"))
        journal.record(:agent_built, task_id: trial_id, signature: signature, composition_id: composition.id,
          composition: composition.to_h, chosen_by: "trial", reason: "trial")
        journal.record(:task_succeeded, id: trial_id, task_id: trial_id, description: "t#{index + 1}", output: "x")
        journal.record(:trial_record, record: {trial_id: trial_id, run_id: run_id, task_id: "t#{index + 1}", scored: true, passed: passed})
        journal.record(:plan_completed, plan_id: trial_id, status: "completed")
        ledger.fold(Agentic::ExecutionJournal.replay(path: journal.path))
        ids << trial_id
      end
    end
    [plan, ids]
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
    sleep 0.002 # the ledger's clock must move on before the trials arrive
    plan
  end

  # The judge a spec's verdicts name
  JUDGE = {"name" => "spec judge", "version" => "1"}.freeze

  # A verdict's model identity for a candidate composition, as the trial
  # runner records it
  # @return [Hash]
  def model_identity(candidate, reported: nil)
    {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider, "host" => candidate.to_h[:host],
                     "reported" => reported, "agentic" => Agentic::VERSION, "ruby_llm" => RubyLLM::VERSION}}
  end

  # Lists the spec judge in the configuration, so its verdicts count
  # @return [void]
  def allow_judge!
    Agentic.configuration.judges = [JUDGE] if Agentic.configuration.respond_to?(:judges=)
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
    allow_judge!
    plan ||= plan!(ledger)
    ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: outcome, signature: signature,
      candidate: candidate.id, current: current&.id, trials: ledger.trials(signature: signature).map { |t| t["id"] },
      validity: validity, judge: JUDGE, model: model_identity(candidate), **options))
  end
end
