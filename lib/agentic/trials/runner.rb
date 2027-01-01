# frozen_string_literal: true

require "open3"
require "securerandom"
require "time"
require "fileutils"

module Agentic
  module Trials
    # Runs a suite under a matrix (ADR-026, #154).
    #
    # 1. Builds the design's conditions and prints its power: the smallest
    #    detectable main effect and interaction. A live run whose detectable
    #    effect is larger than the declared effect of interest is refused,
    #    unless underpowered: true (recorded in the manifest).
    # 2. Renders every condition's request for every task, without calling
    #    the model, and refuses the design if two conditions send identical
    #    requests (#160): a condition that doesn't change what the model
    #    sees can't be measured. A dry run stops here.
    # 3. Writes the analysis plan (plan.json, hashed; ADR-027 point 8) and
    #    the manifest (design, seed, power, decision rule, judge, starting
    #    commit) before the first run, so the rule and the minimum gain are
    #    fixed before any result exists. Nothing is summarized until the
    #    schedule ends: no peeking.
    # 4. Runs the schedule, judging each run in a separate process, and
    #    writes one journal per trial. Stops starting trials once the
    #    journaled cost reaches the budget; a run of unknown cost counts at
    #    the suite's estimate, never as zero.
    # 5. Writes the summary and, for a verdict design, the verdict
    #    (verdict.json), pointing to its plan. An invalid verdict (truncation,
    #    errors, a ceiling or a floor) is inconclusive, never a rejection. Records
    #    the trials and the verdict in the composition ledger only with
    #    fold: true, and then a run counts as a success only if it passed.
    #
    # Trial ids are prefixed with the run's id, so two runs can share a
    # ledger without colliding.
    #
    # Outside items (ADR-027): the judge and the hidden checks (Judge, the
    # suite's assertions and scorers), the rules of proof (the matrix's
    # decision rule and the plan) and the budget are read here, never
    # written; the trial journals are authoritative records.
    class Runner
      # What a run of the runner produced
      # @!attribute [r] status
      #   @return [Symbol] :dry_run, :completed or :budget_stopped
      # @!attribute [r] dir
      #   @return [String, nil] where the manifest, journals and summary are
      # @!attribute [r] power
      #   @return [Hash]
      # @!attribute [r] requests
      #   @return [Hash{String=>Hash{String=>String}}] condition id => task id => request hash
      # @!attribute [r] records
      #   @return [Array<Hash>] one per trial run
      # @!attribute [r] summary
      #   @return [Hash, nil]
      # @!attribute [r] verdict
      #   @return [Verdict, nil] a verdict design's verdict
      # @!attribute [r] run_id
      #   @return [String, nil] prefixes every trial id
      Result = Data.define(:status, :dir, :power, :requests, :records, :summary, :verdict, :run_id)

      # @param suite [Suite]
      # @param matrix [Matrix]
      # @param repetitions [Integer] runs per condition per task
      # @param budget [Float, nil] USD; required for a live run
      # @param seed [Integer, nil] randomizes the order; drawn and recorded when nil
      # @param fold [Boolean] fold the trials into the composition ledger
      # @param underpowered [Boolean] run even if the design can't detect the declared effect
      # @param dry_run [Boolean] build every request, send none
      # @param out [String, nil] output directory (default trials/<suite>-<UTC time>)
      # @param configuration [LegacyConfiguration] credentials and context for the subject
      # @param ledger [CompositionLedger, nil] the ledger fold: true writes to
      # @param io [IO] where progress is printed
      # @param judge [Judge, nil] defaults to a Judge for the suite
      def initialize(suite:, matrix:, repetitions: 3, budget: nil, seed: nil, fold: false, underpowered: false,
        dry_run: false, out: nil, configuration: Agentic.configuration, ledger: nil, io: $stdout, judge: nil)
        @suite = suite
        @matrix = matrix
        @repetitions = Integer(repetitions)
        @budget = budget&.to_f
        @seed = seed.nil? ? Random.new_seed % 2**31 : Integer(seed)
        @fold = fold
        @underpowered = underpowered
        @dry_run = dry_run
        @out = out
        @configuration = configuration
        @ledger = ledger
        @io = io
        @judge = judge
      end

      # @return [Result]
      # @raise [Errors::TrialRefusedError] when the run is refused
      def run
        raise Errors::TrialRefusedError, "repetitions must be at least 1" if @repetitions < 1

        conditions = Design.conditions(@matrix)
        power = Power.check(@matrix, conditions: conditions, tasks: power_tasks, repetitions: @repetitions)
        print_power(conditions, power)
        requests = request_identity(conditions)
        return dry_run_result(conditions, power, requests) if @dry_run

        refuse_live!(power)
        run_live(conditions, power, requests)
      end

      private

      # -- before the run --

      # A verdict is decided on the held-out tasks when the suite has any
      def power_tasks
        deciding_tasks.size
      end

      def deciding_tasks
        held = @suite.held_out_tasks
        (@matrix.verdict? && held.any?) ? held : @suite.tasks
      end

      def print_power(conditions, power)
        say "#{@matrix.design_type} design: #{conditions.size} conditions x #{@suite.tasks.size} tasks x #{@repetitions} = #{power["runs"]} runs (seed #{@seed})"
        sources = deciding_tasks.filter_map(&:source).uniq.size
        if sources.positive? && sources < power_tasks
          say "#{power_tasks} tasks from #{sources} sources: each source is one observation, so the figures below are the best case, when a source's tasks don't move together"
        end
        say format("Smallest detectable main effect: %.1f points (80%% power, 5%% two-sided, baseline %.0f%%)",
          power["main"] * 100, @matrix.baseline_pass_rate * 100)
        say format("Smallest detectable pairwise interaction: %.1f points", power["interaction"] * 100) if power["interaction"]
        if power["tasks_needed"]
          needed = power["tasks_needed"].map { |gain, n| "#{(gain.to_f * 100).round} points: #{n}" }.join(", ")
          say format("Tasks needed (7.85 x s^2 / gain^2 x 1.33, s = %.2f, %s): %s", power["difference_sd"], power["difference_sd_source"], needed)
          say "s is the no-pilot planning value: size the verdict from a pilot on this provider and kind of task" unless @matrix.difference_sd_declared?
        end
        resolution = Design.resolution(@matrix)
        say "Resolution #{resolution}: pairwise interactions are aliased" if resolution && resolution < 5
        power["reasons"].each { |reason| say "Underpowered: #{reason}" }
      end

      # Renders each condition's first request for each task, without
      # sending it, and refuses when two conditions' requests are identical
      def request_identity(conditions)
        requests = conditions.to_h do |condition|
          subject = Subject.new(Assembly.new(@matrix, condition), configuration: @configuration)
          [condition.id, @suite.tasks.to_h { |task| [task.id, subject.render(task)["hash"]] }]
        rescue Errors::AgentError => e
          raise Errors::TrialRefusedError, "#{condition.id} (#{condition.label}) can't be assembled: #{e.message}"
        end
        duplicates = identical_pairs(conditions, requests)
        raise Errors::TrialRefusedError, duplicates unless duplicates.empty?

        say "Request identity: every condition sends a distinct request for every task"
        requests
      end

      def identical_pairs(conditions, requests)
        conditions.combination(2).filter_map do |a, b|
          same = @suite.tasks.select { |t| requests[a.id][t.id] == requests[b.id][t.id] }.map(&:id)
          next if same.empty?

          "#{a.id} (#{a.label}) and #{b.id} (#{b.label}) send identical requests for #{same.join(", ")}: " \
            "the difference between them never reaches the model"
        end
      end

      def dry_run_result(conditions, power, requests)
        say "Dry run: nothing was sent"
        Result.new(status: :dry_run, dir: nil, power: power, requests: requests, records: [], summary: nil, verdict: nil, run_id: nil)
      end

      def refuse_live!(power)
        reasons = []
        reasons << "a live run needs --budget USD" if @budget.nil? || @budget <= 0
        reasons << "the suite must declare estimated_cost_per_run (unknown cost counts at it)" unless @suite.estimated_cost_per_run
        reasons.concat(power["reasons"].map { |r| "underpowered: #{r} (pass --underpowered to run anyway)" }) if power["underpowered"] && !@underpowered
        raise Errors::TrialRefusedError, reasons unless reasons.empty?
      end

      # -- the run --

      def run_live(conditions, power, requests)
        stamp = Time.now.utc.strftime("%Y%m%dT%H%M%SZ")
        @run_id = "#{@suite.name.gsub(/[^\w.-]+/, "_")}-#{stamp}-#{SecureRandom.hex(3)}"
        dir = @out || File.join("trials", "#{@suite.name}-#{stamp}")
        FileUtils.mkdir_p(File.join(dir, "trials"))
        judge = @judge || Judge.new(@suite, started_commit: git_head)
        plan = analysis_plan(conditions, power).write(File.join(dir, "plan.json"))
        say_what_counts(judge, plan)
        write_json(File.join(dir, "manifest.json"), manifest(conditions, power, requests, judge).merge("run_id" => @run_id, "plan" => plan.reference))

        schedule = Design.schedule(conditions, @suite.tasks, repetitions: @repetitions, seed: @seed, interleave: @matrix.verdict?)
        register(plan, schedule) if @fold
        records = []
        spent = 0.0
        schedule.each do |run|
          if spent >= @budget
            say format("Budget reached: $%.4f of $%.2f; %d of %d runs not started", spent, @budget, schedule.size - records.size, schedule.size)
            break
          end
          record = trial(run, judge, dir)
          records << record
          spent += record["budget_cost"]
          fold_trial(dir, record) if @fold
        end

        status = (records.size < schedule.size) ? :budget_stopped : :completed
        summary = summarize(records, conditions, schedule.size, spent)
        write_json(File.join(dir, "summary.json"), summary)
        verdict = verdict_record(summary, records, conditions, plan, judge, status)
        if @fold
          verdict = fold!(dir, records, verdict)
          # The summary written above is the test's; from here it carries the ledger's verdict
          write_json(File.join(dir, "summary.json"), carry_verdict!(summary, verdict)) if verdict
        end
        # The verdict as the ledger recorded it, when folded: its id, date and validity
        write_json(File.join(dir, "verdict.json"), verdict.to_h) if verdict
        print_summary(summary, dir)
        Result.new(status: status, dir: dir, power: power, requests: requests, records: records, summary: summary,
          verdict: verdict, run_id: @run_id)
      ensure
        close_run # a run that died leaves none of its trial ids open
      end

      # Before anything is spent: who judges, and whether a verdict of this
      # run can count
      def say_what_counts(judge, plan)
        say "Judge: #{JSON.generate(judge.identity)}"
        return unless @matrix.verdict?

        limits = @configuration.proof_limits
        problems = limits.problems(plan.to_h) + limits.validity_problems(Time.now + @matrix.validity["days"] * 86_400)
        say "Evidence goes to the slot #{signature(Assembly.new(@matrix, Design.conditions(@matrix).first))}: an approval applies to tasks in that slot"
        say "This run's verdict won't count: #{problems.join("; ")} (see c.proof_limits)" unless problems.empty?
        say_unlisted(judge)
      end

      def say_unlisted(judge)
        return if @configuration.judge_listed?(judge.identity)
        return say("Its verdicts can't count: give the suite's judge a version, so it can be listed") if judge.entry["version"].nil?

        say "Its verdicts count only once a person lists it: Agentic.configure { |c| c.judges = [#{judge.entry.inspect}] }"
      end

      # The ledger holds the plan and every scheduled trial before any runs
      # (ADR-027 point 8): only a trial it expects can be judged, whatever
      # files say later
      def register(plan, schedule)
        fold_ledger.record_plan(plan)
        slots = schedule.map(&:condition).uniq.to_h do |condition|
          assembly = Assembly.new(@matrix, condition)
          [condition.id, {"composition_id" => assembly.composition(configuration: @configuration).id, "signature" => signature(assembly)}]
        end
        fold_ledger.register_run(@run_id, plan: plan,
          trials: schedule.to_h { |run| [trial_id(run), slots.fetch(run.condition.id).merge({"case" => run.task.id, "source" => run.task.source}.compact)] })
        @registered = true
        @folded = []
      end

      def trial_id(run)
        format("%s-t%05d", @run_id, run.index + 1)
      end

      # The analysis plan, fixed before any evidence (ADR-027 point 8)
      def analysis_plan(conditions, power)
        decision = @matrix.decision
        comparison = conditions.first(@matrix.verdict? ? 2 : conditions.size).map { |c| {"id" => c.id, "label" => c.label} }
        comparison = @matrix.verdict? ? {"current" => comparison[0], "candidate" => comparison[1]} : {"conditions" => comparison}
        sample = {"tasks" => power_tasks, "sources" => deciding_tasks.map { |task| task.source || task.id }.uniq.size, "repetitions" => @repetitions,
                  "runs" => Design.conditions(@matrix).size * @suite.tasks.size * @repetitions, "seed" => @seed,
                  "detectable" => power["main"], "underpowered" => power["underpowered"]}
        if @matrix.verdict? && (effect = @matrix.effect_of_interest["main"])&.positive?
          sample["effect_of_interest"] = effect
          sample["tasks_needed"] = Power.tasks_needed(@matrix.difference_sd, effect)
        end
        # The trials a verdict rests on: both versions on every deciding task
        sample["verdict_trials"] = 2 * power_tasks * @repetitions if @matrix.verdict?
        AnalysisPlan.new(comparison: comparison, min_gain: decision["min_gain"],
          decision_rule: decision.merge("test" => "per-task difference, sign-flip permutation (by source when one has several tasks; else exact McNemar at one run per task)",
            "max_errors" => @matrix.max_errors, "max_truncation" => @matrix.max_truncation),
          sample_size: sample,
          stopping_rule: "fixed sample: no early stopping; a run stopped by the budget leaves the verdict incomplete")
      end

      # The verdict of a verdict design, from its deciding section (held-out
      # tasks when the suite has them)
      def verdict_record(summary, records, conditions, plan, judge, status)
        return nil unless @matrix.verdict?

        name = deciding_section(summary)
        decided = summary["sections"][name]["verdict"]
        held = name == "held_out"
        # Errored trials too: the verdict has to survive them (Statistics#verdict)
        trials = records.select { |r| !held || r["held_out"] }
        answered = trials.reject { |r| r["errored"] }
        current, candidate = conditions.first(2).map { |c| Assembly.new(@matrix, c).composition(configuration: @configuration) }
        roles = {conditions[0].id => "current", conditions[1].id => "candidate"}
        reasons = [decided["invalid_reason"]].compact
        reasons << "the budget stopped the run before the planned sample" if status == :budget_stopped
        Verdict.new(plan: plan.reference, judge: judge.identity, outcome: decided["test_outcome"],
          valid: decided["valid"] != false, invalid_reasons: reasons, trials: trials.map { |r| r["trial_id"] },
          model: answered.group_by { |r| roles[r["condition_id"]] }.transform_values { |rs| rs.first["model"] },
          validity: trials.first&.fetch("validity", nil) || validity, current: current.id, candidate: candidate.id,
          signature: signature(Assembly.new(@matrix, conditions[1])), statistics: test_figures(decided).merge("section" => name))
      end

      def deciding_section(summary)
        summary["sections"].key?("held_out") ? "held_out" : "all"
      end

      # The test's figures without its own word on validity: the verdict they
      # belong to says that, once. test_outcome stays
      def test_figures(decided)
        decided.except("valid", "outcome", "invalid_reason", *(@fold ? ["checked_by"] : []))
      end

      # Puts the verdict the ledger recorded in the summary's deciding
      # section, over what the test alone said, so the two can't disagree
      def carry_verdict!(summary, verdict)
        section = summary["sections"][deciding_section(summary)]
        section["verdict"] = section["verdict"].except("invalid_reason").merge("valid" => verdict.valid, "outcome" => verdict.outcome,
          "checked_by" => "ledger", "verdict_id" => verdict.id, "judge_listed" => @configuration.judge_listed?(verdict.judge),
          **(verdict.valid ? {} : {"invalid_reason" => verdict.invalid_reasons.join("; ")}))
        summary
      end

      # The slot a trial is evidence for. A verdict's candidate competes for
      # the current version's slot, whatever parts it adds or drops, so both
      # versions' trials carry the current version's; a slot is a label
      # (ADR-027 point 3). In any other design each condition has its own
      def signature(assembly)
        return @matrix.slot if @matrix.slot

        assembly = Assembly.new(@matrix, Design.conditions(@matrix).first) if @matrix.verdict?
        Composition.signature(assembly.capabilities.map { |c| c["name"] }, assembly.role)
      end

      def trial(run, judge, dir)
        assembly = Assembly.new(@matrix, run.condition)
        started_at = Time.now.utc.iso8601(3)
        attempt = Subject.new(assembly, configuration: @configuration).run(run.task)
        verdict = judge.score(run.task, attempt.completed? ? attempt.output : nil)
        record = trial_record(run, assembly, attempt, verdict, judge).merge("started_at" => started_at)
        write_journal(File.join(dir, "trials", "#{record["trial_id"]}.jsonl"), record, assembly, attempt)
        record
      end

      def trial_record(run, assembly, attempt, verdict, judge)
        judged = verdict["passed"].nil? ? nil : {passed: verdict["passed"], source: "trial judge"}
        outcome = Outcome.classify(attempt.outcome_line, judged)
        stats = attempt.stats
        cost = stats&.cost
        first = attempt.requests.first || {}
        {
          "trial_id" => trial_id(run), "run_id" => @run_id,
          "condition_id" => run.condition.id, "levels" => run.condition.levels,
          "task_id" => run.task.id, "source" => run.task.source, "task_version" => run.task.version, "held_out" => run.task.held_out,
          "repetition" => run.repetition, "seed" => @seed,
          "suite" => {"name" => @suite.name, "version" => @suite.version, "sha256" => @suite.sha256},
          "matrix" => {"name" => @matrix.name, "sha256" => @matrix.sha256},
          "model" => model_identity(assembly, stats, first),
          "judge" => judge.identity,
          "parts" => attempt.parts, "shares" => @matrix.shares,
          "request_hash" => first["hash"], "request_hashes" => attempt.requests.map { |r| r["hash"] },
          "tokens" => tokens(stats), "cost" => cost, "budget_cost" => cost || (attempt.sent? ? @suite.estimated_cost_per_run : 0.0),
          # How the run ended, by the rule the ledger folds it with
          "completed" => outcome["completed"], "sent" => attempt.sent?, "answered" => attempt.answered?,
          "finish_reason" => attempt.finish_reason,
          "truncated" => outcome["truncated"],
          "errored" => outcome["errored"],
          "passed" => outcome["passed"] == true,
          "failed" => outcome["failed"],
          "scored" => !verdict["passed"].nil?,
          # No evidence either way: no answer, or an answer the judge couldn't score
          "missing" => outcome["errored"] || (outcome["completed"] && verdict["passed"].nil?),
          "error" => attempt.error, "judge_detail" => verdict["detail"], "judge_error" => verdict["error"],
          "validity" => validity, "duration" => attempt.duration,
          "output" => attempt.output, "requests" => attempt.requests.map { |r| r.slice("hash", "provider", "host", "protocol", "payload") }
        }
      end

      def model_identity(assembly, stats, request)
        config = assembly.llm_config
        {"requested" => assembly.model, "provider" => request["provider"] || assembly.provider,
         "reported" => stats&.model, "host" => request["host"],
         "api" => request["protocol"] || "default", "ruby_llm" => RubyLLM::VERSION, "agentic" => VERSION,
         "settings" => {"temperature" => config.temperature, "max_tokens" => config.max_tokens,
                        "provider_options" => config.provider_options}}
      end

      def tokens(stats)
        return nil unless stats&.usage_reported?

        {"input" => stats.prompt_tokens, "output" => stats.completion_tokens, "total" => stats.total_tokens}
      end

      def validity
        limits = @matrix.validity
        {"expires_at" => (Time.now.utc + limits["days"].to_f * 86_400).iso8601,
         "scope" => limits["scope"] || "this composition set, these models and this suite",
         "expired_means" => "unknown"}
      end

      # One ExecutionJournal per trial: agent_built and task_* events in the
      # 0.5 shape (so the ledger can fold it; the outcome line's id is the
      # trial id, so the ledger keys the trial by it), the full
      # trial_record, and plan_completed with the trial id as the plan id
      def write_journal(path, record, assembly, attempt)
        journal = ExecutionJournal.new(path: path)
        id = record["trial_id"]
        composition = assembly.composition(configuration: @configuration)
        journal.record(:agent_built, task_id: id, composition: composition.to_h, composition_id: composition.id,
          signature: signature(assembly), chosen_by: "trial", reason: record["levels"].map { |f, l| "#{f}=#{l}" }.join(", "))
        usage = record["tokens"] ? {prompt_tokens: record.dig("tokens", "input"), completion_tokens: record.dig("tokens", "output"), total_tokens: record.dig("tokens", "total")} : {}
        if attempt.completed?
          journal.record(:task_succeeded, id: id, task_id: id, description: record["task_id"], output: attempt.output,
            completed: true, truncated: false, finish_reason: attempt.finish_reason,
            model: record.dig("model", "reported"), cost: record["cost"], duration: attempt.duration, **usage)
        else
          journal.record(:task_failed, id: id, task_id: id, description: record["task_id"], error: attempt.error&.fetch("message", nil),
            error_type: attempt.error&.fetch("type", nil), completed: false, truncated: attempt.truncated?,
            finish_reason: attempt.finish_reason, model: record.dig("model", "reported"), cost: record["cost"],
            **{environment: attempt.error&.fetch("environment", nil), answered: (false unless attempt.answered?)}.compact)
        end
        journal.record(:trial_record, record: record)
        journal.record(:plan_completed, plan_id: id, status: attempt.completed? ? "completed" : "failed")
      end

      def manifest(conditions, power, requests, judge)
        {"suite" => {"name" => @suite.name, "version" => @suite.version, "sha256" => @suite.sha256,
                     "tasks" => @suite.tasks.map { |t| {"id" => t.id, "version" => t.version, "held_out" => t.held_out, "source" => t.source}.compact }},
         "matrix" => @matrix.data.merge("sha256" => @matrix.sha256),
         "design" => {"type" => @matrix.design_type, "resolution" => Design.resolution(@matrix),
                      "conditions" => conditions.map(&:to_h), "repetitions" => @repetitions, "seed" => @seed,
                      "interleaved" => @matrix.verdict?},
         "power" => power, "underpowered_override" => power["underpowered"] && @underpowered,
         "decision" => @matrix.decision, "effect_of_interest" => @matrix.effect_of_interest,
         "budget" => @budget, "estimated_cost_per_run" => @suite.estimated_cost_per_run,
         "fold" => @fold, "judge" => judge.identity, "request_hashes" => requests,
         "started_at" => Time.now.utc.iso8601, "started_commit" => git_head}
      end

      # -- after the run --

      def summarize(records, conditions, planned, spent)
        sections = {"all" => records}
        held = records.select { |r| r["held_out"] }
        unless held.empty?
          sections = {"screen" => records.reject { |r| r["held_out"] }, "held_out" => held}
        end
        {"suite" => @suite.name, "matrix" => @matrix.name, "design" => @matrix.design_type, "seed" => @seed,
         "runs_planned" => planned, "runs_started" => records.size, "incomplete" => records.size < planned,
         "conditional_on" => "these effects hold for this composition set, these models and this suite; " \
                             "they are not fixed properties of a part",
         "decision" => @matrix.decision, "alerts" => alerts(records, conditions),
         "outcomes" => outcomes(records), "usage" => usage(records, spent),
         "sections" => sections.transform_values { |rs| section(rs, conditions) }}
      end

      def section(records, conditions)
        stats = Statistics.new(records, conditions: conditions, factors: @matrix.factors, seed: @seed)
        result = {"tasks" => records.map { |r| r["task_id"] }.uniq.size, "per_condition" => bounded(stats.per_condition),
                  "truncation" => share(records, conditions, "truncated"), "errors" => share(records, conditions, "missing"),
                  "untested" => untested(records, conditions)}
        if @matrix.verdict?
          decision = @matrix.decision
          result["verdict"] = stats.verdict(current: conditions[0].id, candidate: conditions[1].id,
            min_gain: decision["min_gain"].to_f, alpha: decision["alpha"].to_f, rule: decision["rule"]).merge("valid" => true)
          flag_share!(result["verdict"], result["truncation"], @matrix.max_truncation, "cut off by the output limit")
          flag_share!(result["verdict"], result["errors"], @matrix.max_errors, "got no answer from the model, or no score")
          result["untested"].each { |id, note| invalidate!(result["verdict"], note) if result["errors"][id]["rate"] > @matrix.max_errors }
          flag_bounds!(result["verdict"], result["per_condition"], conditions[0].id, conditions[1].id)
          invalidate!(result["verdict"], Statistics.missing_problem(result["verdict"]))
          changed_models(records, conditions).each { |note| invalidate!(result["verdict"], note) }
          decide_validity!(result["verdict"])
          result["verdict"]["checked_by"] = "runner only"
        else
          result["effects"] = stats.effects
          result["model_comparison"] = stats.model_comparison
        end
        result
      end

      # Conditions more than one model answered (an alias that moved during
      # the run): the verdict would be about neither
      # @return [Array<String>]
      def changed_models(records, conditions)
        conditions.filter_map do |condition|
          models = records.select { |r| r["condition_id"] == condition.id && r["completed"] }.filter_map { |r| r.dig("model", "reported") }.uniq
          "#{condition.id} was answered by #{models.size} models (#{models.join(", ")})" if models.size > 1
        end
      end

      # Conditions the model didn't answer in some of their runs, each with a
      # line that says so: they were not beaten, they weren't tested
      # @return [Hash{String=>String}]
      def untested(records, conditions)
        conditions.filter_map do |condition|
          runs = records.select { |r| r["condition_id"] == condition.id }
          silent = runs.select { |r| r["missing"] }
          next if silent.empty?

          why = silent.map { |r| unanswered(r) }.tally.max_by(&:last).first
          [condition.id, "#{condition.id} (#{condition.label}) couldn't be tested in #{silent.size} of #{runs.size} runs: #{why}"]
        end.to_h
      end

      def unanswered(record)
        return "the judge gave no score (#{record["judge_error"].to_s[0, 200]})" if record["completed"]

        cause = record["error"] ? record["error"].values_at("type", "message").join(": ")[0, 200] : "the reply ended with #{record["finish_reason"] || "no finish reason"}"
        "#{record["sent"] ? "the model gave no answer" : "nothing was sent"} (#{cause})"
      end

      # What a person should look at whatever the verdict says: a version
      # that can't be tested may not be working for its users either
      # @return [Array<String>]
      def alerts(records, conditions)
        roles = @matrix.verdict? ? {conditions[0].id => "current", conditions[1].id => "candidate"} : {}
        errors = share(records, conditions, "missing")
        untested(records, conditions).filter_map do |id, note|
          "the #{roles.fetch(id, "")} version ".squeeze(" ") + note if errors[id]["rate"] > @matrix.max_errors
        end
      end

      # Per condition: runs with this flag (truncated, errored), and their share
      def share(records, conditions, flag)
        conditions.to_h do |condition|
          rs = records.select { |r| r["condition_id"] == condition.id }
          hit = rs.count { |r| r[flag] }
          [condition.id, {"runs" => rs.size, flag => hit, "rate" => rs.empty? ? 0.0 : hit.fdiv(rs.size)}]
        end
      end

      # A verdict whose conditions were cut off by the output limit (#166),
      # or ended in errors, more often than the matrix allows
      # (max_truncation, default 0; max_errors, default 0.05) compares those, not the
      # change, so it is marked invalid whatever its outcome
      def flag_share!(verdict, shares, limit, what)
        over = shares.select { |_, t| t["rate"] > limit }
        return if over.empty?

        counts = over.map { |id, t| "#{id} #{t.values_at("truncated", "missing").compact.first}/#{t["runs"]}" }.join(", ")
        invalidate!(verdict, "#{what} above #{(limit * 100).round(1)}%: #{counts}")
      end

      def invalidate!(verdict, reason)
        return unless reason

        verdict["valid"] = false
        verdict["invalid_reason"] = [verdict["invalid_reason"], reason].compact.join("; ")
      end

      # Marks each condition's pass rate at a ceiling (above matrix ceiling,
      # default 90%) or a floor (below matrix floor, default 10%) (#168)
      def bounded(per_condition)
        per_condition.transform_values do |c|
          rate = c["pass_rate"]
          bound = if rate.nil? then nil
          elsif rate > @matrix.ceiling then "ceiling"
          elsif rate < @matrix.floor then "floor"
          end
          c.merge("bound" => bound)
        end
      end

      # A bound blocks only the direction it makes impossible (#168):
      # * both conditions at the same bound: the difference is about zero by
      #   construction, so any outcome is invalid;
      # * the current condition at the ceiling leaves no room to show a
      #   gain: a promote, or a reject for falling short of min_gain, is
      #   invalid; a reject for significant harm stands;
      # * the current condition at the floor leaves no room to show harm: a
      #   reject for harm is invalid; a promote stands.
      # The candidate's bound alone blocks nothing.
      def flag_bounds!(verdict, per_condition, current, candidate)
        at = ->(id) { per_condition.dig(id, "bound") }
        outcome = verdict["outcome"]
        harm = outcome == "reject" && Statistics.harm?(verdict["mean_difference"].to_f, verdict["p_value"].to_f, verdict["alpha"].to_f)
        blocked = if at.call(current) && at.call(current) == at.call(candidate)
          "both conditions at the #{at.call(current)}: the comparison can't show a difference"
        elsif at.call(current) == "ceiling" && (outcome == "promote" || (outcome == "reject" && !harm))
          "the current condition at the ceiling leaves no room to show a gain"
        elsif at.call(current) == "floor" && harm
          "the current condition at the floor leaves no room to show harm"
        end
        return unless blocked

        rates = [current, candidate].map { |id| "#{id} #{(per_condition.dig(id, "pass_rate").to_f * 100).round(1)}%" }.join(", ")
        invalidate!(verdict, "#{blocked} (#{rates})")
      end

      # Invalid means inconclusive, never reject (ADR-027 point 4, #171),
      # by the one rule Verdict keeps: what the test said is kept as
      # test_outcome
      def decide_validity!(verdict)
        verdict["test_outcome"] = verdict["outcome"]
        verdict["outcome"] = Verdict.decided_outcome(verdict["test_outcome"], verdict["valid"] != false)
      end

      def outcomes(records)
        {"completed" => records.count { |r| r["completed"] }, "not_completed" => records.count { |r| !r["completed"] },
         "passed" => records.count { |r| r["passed"] }, "failed" => records.count { |r| r["failed"] },
         "unscored" => records.count { |r| !r["scored"] }, "truncated" => records.count { |r| r["truncated"] },
         "errored" => records.count { |r| r["errored"] }}
      end

      def usage(records, spent)
        totals = records.filter_map { |r| r["tokens"] }
        {"input_tokens" => totals.sum { |t| t["input"].to_i }, "output_tokens" => totals.sum { |t| t["output"].to_i },
         "cost_known" => records.sum { |r| r["cost"].to_f }, "runs_cost_unknown" => records.count { |r| r["cost"].nil? },
         "budget_spent" => spent, "budget" => @budget}
      end

      # Records the trials (each journal's trial_record carries the judge's
      # verdict) and the verdict in the ledger
      # @return [Verdict, nil] the verdict as the ledger recorded it
      def fold!(dir, records, verdict)
        ledger = fold_ledger
        # Any trial that couldn't be folded as it finished: this time it raises
        records.each { |record| ledger.fold(trial_state(dir, record)) unless @folded.include?(record["trial_id"]) }
        close_run
        say "Folded #{records.size} trial(s) into #{ledger.path}"
        return nil unless verdict

        recorded = ledger.record_verdict(verdict)
        say "Verdict #{recorded.id}: #{recorded.outcome}#{" (invalid: #{recorded.invalid_reasons.join("; ")})" unless recorded.valid}"
        say "Its judge isn't listed, so it recommends nothing yet" unless @configuration.judge_listed?(recorded.judge)
        recorded
      end

      # Folds a trial as soon as it finishes, so little time is left to plant
      # another under its id. A ledger that fails now is tried again at the
      # end (#fold!), after the paid results are written
      def fold_trial(dir, record)
        fold_ledger.fold(trial_state(dir, record))
        @folded << record["trial_id"]
      rescue SystemCallError, Errors::LedgerDamagedError => e
        say "Couldn't fold #{record["trial_id"]} yet: #{e.message}"
      end

      def trial_state(dir, record)
        ExecutionJournal.replay(path: File.join(dir, "trials", "#{record["trial_id"]}.jsonl"))
      end

      # From here on a trial of this run the ledger doesn't hold stays unjudged
      def close_run
        return unless @registered

        @registered = false
        fold_ledger.close_run(@run_id)
      end

      # @return [CompositionLedger] the ledger fold: true writes to
      def fold_ledger
        @fold_ledger ||= @ledger || CompositionLedger.new
      end

      def print_summary(summary, dir)
        o = summary["outcomes"]
        say "#{summary["runs_started"]} runs: #{o["passed"]} passed, #{o["failed"]} failed, #{o["unscored"]} unscored, " \
          "#{o["not_completed"]} did not complete (#{o["truncated"]} cut off by the output limit, #{o["errored"]} errors)"
        summary["sections"].each do |name, section|
          section["per_condition"].each do |id, c|
            next unless c["pass_rate"]

            lo, hi = c["ci"]
            say format("  [%s] %s %s: %.1f%% (95%% CI %s)", name, id, c["label"], c["pass_rate"] * 100,
              lo ? format("%.1f-%.1f", lo * 100, hi * 100) : "n/a")
          end
          section["per_condition"].each do |id, c|
            say "  [#{name}] #{id} is at the #{c["bound"]}" if c["bound"]
          end
          section["untested"].each_value { |note| say "  [#{name}] #{note}" }
          if (verdict = section["verdict"])
            invalid = " (INVALID: #{verdict["invalid_reason"]}; the test alone said #{verdict["test_outcome"]})" if verdict["valid"] == false
            alone = " (the test alone: not checked by a ledger, so it approves nothing)" if verdict["checked_by"] == "runner only"
            say "  [#{name}] verdict: #{verdict["outcome"]}#{invalid}#{alone}"
          end
        end
        say format("Cost: $%.4f known, %d run(s) unpriced; budget used $%.4f", summary.dig("usage", "cost_known"),
          summary.dig("usage", "runs_cost_unknown"), summary.dig("usage", "budget_spent"))
        summary["alerts"].each { |alert| say "ALERT: #{alert}" }
        say "Wrote #{dir}"
      end

      def git_head
        out, status = Open3.capture2("git", "rev-parse", "HEAD", err: File::NULL)
        status.success? ? out.strip : nil
      rescue SystemCallError
        nil
      end

      def write_json(path, data)
        File.write(path, JSON.pretty_generate(data, max_nesting: 0) + "\n")
      end

      def say(line)
        @io&.puts(line)
      end
    end
  end
end
