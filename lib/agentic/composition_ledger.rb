# frozen_string_literal: true

require "json"
require "fileutils"
require "securerandom"
require "time"

module Agentic
  # What survived, as records (ADR-025 point 4, ADR-027 points 1, 3 and 4).
  #
  # The ledger keeps one trial record per journaled attempt, keyed by the
  # attempt's stable id, and the verdicts decided on them. Totals are never
  # stored: {#lookup} computes them from the trial records, so they can
  # always be recomputed and audited. Evidence is keyed by composition id;
  # the signature is only a label for the slot.
  #
  # Outcomes are kept apart: completed, passed, failed, truncated and
  # declined. A whole answer counts as a success only when a verdict source
  # (a trial judge, assertions or an evaluation report) says it passed, and
  # as a failure when one says it didn't. A completed attempt nothing judged
  # is unjudged and moves no score. An attempt that gave no whole answer
  # (an error, or a reply cut off by the output limit) counts as a failure.
  # A person's no (a decline) is counted, but is not a run.
  #
  # A composition is promoted for its signature only when its latest valid
  # verdict is an unexpired promote ({#record_verdict}, {Standing#promotion});
  # a tally of runs never promotes anything. A verdict rests on judged
  # trials the ledger holds and on a plan the ledger stored before them.
  # Selection reads the computed scores (EvidenceCompositionStrategy).
  #
  # The ledger is one JSON file, by default next to the agent store. Every
  # change happens under an exclusive flock on `<path>.lock` and lands by
  # rename. A ledger written before 0.6 (format 1, stored increments) is
  # read as legacy, unjudged evidence: kept, never counted, and cleared by
  # `agentic ledger reset`.
  #
  # The ledger is one of the authoritative records, an outside item
  # (ADR-027). The runtime still writes it in-process when a journal is
  # folded at plan_completed; moving it out of the candidate's reach is
  # Phase 2 work.
  #
  # @example Fold a journal and read the standing of a slot
  #   ledger = Agentic::CompositionLedger.new
  #   ledger.fold(Agentic::ExecutionJournal.replay(path: "run.jsonl"))
  #   ledger.lookup("writer:text_generation").entries # => composition id => Entry
  class CompositionLedger
    # Layout version written into the file
    FORMAT = 2

    # Score of a composition with no judged runs
    UNTRIED_SCORE = 0.5

    # Trial fields kept when nil: nil says "unjudged" or "unknown"
    KEPT_NIL = %w[passed finish_reason].freeze

    # One composition's totals within a signature, computed from its trials
    # @!attribute [r] composition_id
    #   @return [String]
    # @!attribute [r] composition
    #   @return [Composition]
    # @!attribute [r] runs
    #   @return [Integer] successes + failures (judged runs and runs with no answer)
    # @!attribute [r] successes
    #   @return [Integer] runs a verdict source passed
    # @!attribute [r] failures
    #   @return [Integer]
    # @!attribute [r] declines
    #   @return [Integer]
    # @!attribute [r] evaluated
    #   @return [Integer] completed runs a verdict source decided
    # @!attribute [r] unjudged
    #   @return [Integer] completed runs nothing judged; they move no score
    # @!attribute [r] truncated
    #   @return [Integer] runs cut off by the output limit
    # @!attribute [r] tokens
    #   @return [Integer, nil] total tokens over trials that reported them
    # @!attribute [r] cost
    #   @return [Float, nil] USD over trials RubyLLM could price; nil if none
    # @!attribute [r] last_seen
    #   @return [String, nil] ISO 8601 time of its latest trial
    # @!attribute [r] trial_ids
    #   @return [Array<String>] the trials the totals were computed from
    Entry = Data.define(:composition_id, :composition, :runs, :successes, :failures, :declines, :evaluated,
      :unjudged, :truncated, :tokens, :cost, :last_seen, :trial_ids) do
      # @return [Float] (successes + 1) / (runs + 2)
      def score
        CompositionLedger.score(successes, runs)
      end

      # @return [String] e.g. "1/2"
      def record
        "#{successes}/#{runs}"
      end
    end

    # The evidence for one signature
    # @!attribute [r] signature
    #   @return [String]
    # @!attribute [r] entries
    #   @return [Hash{String=>Entry}] composition id => entry
    # @!attribute [r] verdicts
    #   @return [Array<Verdict>] verdicts on its compositions, oldest first
    Standing = Data.define(:signature, :entries, :verdicts) do
      # The verdict that promotes a composition. Per candidate, only its
      # latest valid verdict counts, so a later reject or inconclusive
      # revokes an earlier promote; an invalid verdict decides nothing.
      # Among candidates whose latest valid verdict is an unexpired
      # promote, the most recently decided wins. A tally never promotes.
      # @param now [Time]
      # @return [Verdict, nil]
      def promotion(now = Time.now)
        latest = verdicts.select(&:valid).group_by(&:candidate).map { |_, decided| decided.last }
        latest.select { |verdict| verdict.promotes?(now) }.max_by(&:decided_at)
      end

      # @return [String, nil] the promoted composition's id
      def promoted_id
        promotion&.candidate
      end

      # @return [String, nil] when its verdict was decided (ISO 8601)
      def promoted_at
        promotion&.decided_at
      end

      # @return [Entry, nil] the promoted composition's entry
      def promoted
        entries[promoted_id] if promoted_id
      end

      # @param composition_id [String]
      # @return [Entry, nil]
      def [](composition_id)
        entries[composition_id]
      end
    end

    class << self
      # The smoothed success rate
      # @param successes [Integer]
      # @param runs [Integer]
      # @return [Float]
      def score(successes, runs)
        (successes + 1.0) / (runs + 2)
      end

      # Where the ledger lives unless told otherwise: ledger.json in the
      # directory that holds the agent store
      # @param configuration [LegacyConfiguration]
      # @return [String]
      def default_path(configuration = Agentic.configuration)
        File.join(File.dirname(File.expand_path(configuration.agent_store_path)), "ledger.json")
      end

      # @return [Boolean] true when AGENTIC_LEDGER=off
      def disabled_by_env?
        ENV["AGENTIC_LEDGER"].to_s.strip.casecmp?("off")
      end

      # Turns a `ledger:` option into a ledger, or nil when off.
      # @param option [CompositionLedger, Boolean, nil] false turns it off; a
      #   ledger is used as given; true or nil means the default ledger
      # @return [CompositionLedger, nil] nil when off (by option or AGENTIC_LEDGER=off)
      def resolve(option = nil)
        return nil if option == false || disabled_by_env?
        return option if option.respond_to?(:fold) && option.respond_to?(:lookup)

        new
      end
    end

    # @return [String] absolute path of the ledger file
    attr_reader :path

    # @param path [String] the ledger file (created on first write)
    def initialize(path: self.class.default_path)
      @path = File.expand_path(path)
    end

    # Records a replayed journal's attempts as trials: one per attempt that
    # ran under an agent_built entry and belongs to a finished plan (a torn
    # run's tail is left out). Every attempt is its own trial, so a failure
    # before a retry's success is kept.
    #
    # Folding again is safe: trials are keyed by the attempt's stable id, so
    # nothing is counted or charged twice. A later fold carrying a verdict
    # source re-scores the trials it judges; a fold without one never
    # un-judges a trial.
    #
    # Verdict sources: trial_record lines in the journal (the trial
    # runner's judge), then the evaluation report.
    #
    # @param state [ExecutionJournal::ReplayedState] a replayed journal
    # @param evaluation [RubyLLM::Evaluation::Report, nil] optional. Each
    #   trial names a task id (its case's metadata "task_id", else the case
    #   name); a completed attempt of that task passes only if all its
    #   trials passed.
    # @return [Array<String>] ids of the trials this call added or re-scored
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def fold(state, evaluation: nil)
      judged = journal_verdicts(state).merge(evaluation_verdicts(evaluation))

      update do |data|
        forgotten = data["forgotten"].to_h { |id| [id, true] }
        (state.attempts || []).filter_map do |attempt|
          next if forgotten[attempt.id]

          record = trial_record(data, state, attempt, judged)
          next unless record

          record = JSON.parse(JSON.generate(record))
          existing = data["trials"][attempt.id]
          if existing && !existing["passed"].nil? && record["passed"].nil?
            record = record.merge(existing.slice("passed", "failed", "verdict_source"))
          end
          next if existing == record

          data["trials"][attempt.id] = record
          attempt.id
        end
      end
    end

    # Records an analysis plan before any of its evidence exists (ADR-027
    # point 8). The ledger keeps the plan itself, keyed by its hash, and
    # the time it received it; {#record_verdict} checks a verdict's plan
    # against both. Recording the same plan again keeps the first record.
    # @param plan [AnalysisPlan]
    # @return [Hash] the stored plan ("sha256", "recorded_at", and the plan's fields)
    def record_plan(plan)
      update do |data|
        data["plans"][plan.sha256] ||= plan.to_h.merge("sha256" => plan.sha256, "recorded_at" => now)
      end
    end

    # @param sha256 [String] a plan's hash
    # @return [Hash, nil] the stored plan
    def plan(sha256)
      read["plans"][sha256]
    end

    # Records a verdict (ADR-027 points 4 and 8). The ledger sets
    # decided_at; a caller's is ignored. The verdict is recorded invalid,
    # so it decides nothing, when:
    # * it cites no trials, or trials the ledger doesn't hold;
    # * a cited trial ran neither its current nor its candidate
    #   composition, or comes from another slot, or wasn't judged;
    # * none of its trials ran the candidate;
    # * its plan isn't in the ledger ({#record_plan}), doesn't match its
    #   hash or date, or was recorded after its first trial.
    # @param verdict [Verdict]
    # @return [Verdict] the verdict as recorded
    # @raise [ArgumentError] for a verdict with no candidate, no signature
    #   or no expiry, or one that limits its uses (not enforced: verdicts
    #   expire by date)
    def record_verdict(verdict)
      check_verdict_shape!(verdict)
      update do |data|
        recorded = Verdict.from_h(verdict.to_h.merge("decided_at" => now)).invalidate(*verdict_problems(data, verdict))
        data["verdicts"][recorded.id] = recorded.to_h
        recorded
      end
    end

    # The evidence for a signature, computed from its trials
    # @param signature [String]
    # @return [Standing, nil] nil when the ledger has no trials or verdicts for it
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def lookup(signature)
      data = read
      trials = data["trials"].select { |_, t| t["signature"] == signature }
      verdicts = data["verdicts"].values.select { |v| v["signature"] == signature }
      return nil if trials.empty? && verdicts.empty?

      entries = trials.group_by { |_, t| t["composition_id"] }.to_h do |id, pairs|
        [id, entry(id, data["compositions"][id], pairs)]
      end
      Standing.new(signature: signature, entries: entries,
        verdicts: verdicts.map { |v| Verdict.from_h(v) }.sort_by(&:decided_at))
    end

    # @param signature [String, nil] only this signature's
    # @return [Array<Hash>] trial records, oldest first
    def trials(signature: nil)
      read["trials"].values.select { |t| signature.nil? || t["signature"] == signature }.sort_by { |t| t["at"].to_s }
    end

    # @return [Array<String>] every signature with evidence, sorted
    def signatures
      data = read
      (data["trials"].values + data["verdicts"].values).map { |r| r["signature"] }.compact.uniq.sort
    end

    # @return [Hash, nil] the pre-0.6 ledger kept as legacy, unjudged evidence
    def legacy
      read["legacy"]
    end

    # Erases a signature's trials and verdicts. Its trials stay forgotten,
    # so refolding an old journal doesn't bring the evidence back.
    # @param signature [String]
    # @return [Boolean] whether there was anything to forget
    def forget(signature)
      update do |data|
        ids = data["trials"].select { |_, t| t["signature"] == signature }.keys
        verdicts = data["verdicts"].select { |_, v| v["signature"] == signature }.keys
        ids.each { |id| data["trials"].delete(id) }
        verdicts.each { |id| data["verdicts"].delete(id) }
        data["forgotten"] |= ids
        !(ids.empty? && verdicts.empty?)
      end
    end

    # Erases the whole ledger, legacy evidence included
    # @return [void]
    def reset!
      update { |data| data.replace(empty) }
      nil
    end

    # @return [Hash] the ledger as stored (String keys)
    def to_h
      read
    end

    private

    def empty
      {"format" => FORMAT, "compositions" => {}, "trials" => {}, "plans" => {}, "verdicts" => {}, "forgotten" => [], "legacy" => nil}
    end

    def now
      Time.now.utc.iso8601(3)
    end

    def check_verdict_shape!(verdict)
      raise ArgumentError, "a verdict needs a candidate composition id" if verdict.candidate.to_s.empty?
      raise ArgumentError, "a verdict needs a signature" if verdict.signature.to_s.empty?
      raise ArgumentError, "a verdict needs validity expires_at" unless time(verdict.validity["expires_at"])
      return unless verdict.validity.key?("uses")

      raise ArgumentError, "validity uses isn't enforced: a verdict holds until it expires"
    end

    # Why a verdict can't be relied on; empty when it can
    def verdict_problems(data, verdict)
      cited = verdict.trials
      held = cited.filter_map { |id| data["trials"][id] }
      ran = [verdict.current, verdict.candidate].compact
      problems = []
      problems << "it cites no trials" if cited.empty?
      problems << "#{cited.size - held.size} of its trials are not in the ledger" if held.size < cited.size
      {"ran another composition" => ->(t) { !ran.include?(t["composition_id"]) },
       "are from another slot" => ->(t) { t["signature"] != verdict.signature },
       "were not judged" => ->(t) { t["passed"].nil? }}.each do |reason, bad|
        n = held.count(&bad)
        problems << "#{n} of its trials #{reason}" if n.positive?
      end
      problems << "none of its trials ran the candidate" if held.none? { |t| t["composition_id"] == verdict.candidate }
      problems.concat(plan_problems(data, verdict, held))
    end

    # A verdict's plan must be the one the ledger stored before its first trial
    def plan_problems(data, verdict, held)
      stored = data["plans"][verdict.plan["sha256"].to_s]
      return ["its plan is not in the ledger"] unless stored
      return ["its stored plan doesn't match its hash"] unless AnalysisPlan.from_h(stored).sha256 == verdict.plan["sha256"]
      return ["its plan's date doesn't match the stored plan"] unless stored["created_at"] == verdict.plan["created_at"]

      first = held.filter_map { |t| time(t["started_at"] || t["at"]) }.min
      planned = [time(stored["created_at"]), time(stored["recorded_at"])]
      return ["its plan has no readable date"] if planned.any?(&:nil?)

      (first && planned.max > first) ? ["its plan was written after its first trial"] : []
    end

    # @return [Time, nil] nil for a missing or malformed ISO 8601 time
    def time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def read
      return empty unless File.exist?(@path)

      data = JSON.parse(File.read(@path))
      return empty.merge(data) if data.is_a?(Hash) && data["format"] == FORMAT && data["trials"].is_a?(Hash)
      return empty.merge("legacy" => data) if legacy?(data)

      raise Errors::LedgerDamagedError.new(@path, "not a ledger")
    rescue JSON::ParserError => e
      raise Errors::LedgerDamagedError.new(@path, "unparseable JSON: #{e.message[0, 60]}")
    end

    # A format 1 ledger: stored increments per signature
    def legacy?(data)
      data.is_a?(Hash) && data["signatures"].is_a?(Hash) && data["folded_plans"].is_a?(Array)
    end

    # Read-modify-write under an exclusive lock, landing by rename
    def update
      FileUtils.mkdir_p(File.dirname(@path))
      File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o644) do |lock|
        lock.flock(File::LOCK_EX)
        data = read
        result = yield data
        write(data)
        result
      end
    end

    def write(data)
      temp = "#{@path}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
      File.open(temp, "w", 0o644) do |file|
        file.write(JSON.pretty_generate(data))
        file.write("\n")
        file.flush
        file.fsync
      end
      File.rename(temp, @path)
    ensure
      FileUtils.rm_f(temp) if temp && File.exist?(temp)
    end

    # The trial record of one attempt; nil for attempts that are not evidence
    def trial_record(data, state, attempt, judged)
      build = attempt.build
      return nil unless build && build[:signature] && attempt.plan_id

      composition = Composition.from_h(build[:composition] || {})
      id = build[:composition_id] || composition.id
      data["compositions"][id] ||= JSON.parse(JSON.generate(composition.to_h))
      line = attempt.outcome
      outcome(line, judged[attempt.task_id]).merge(
        "id" => attempt.id, "plan_id" => attempt.plan_id, "task_id" => attempt.task_id, "attempt" => attempt.number,
        "signature" => build[:signature], "composition_id" => id, "chosen_by" => build[:chosen_by],
        "parts_mismatch" => build[:parts_mismatch] == true, "requested_composition_id" => build[:requested_composition_id],
        "model" => line[:model], "cost" => line[:cost].is_a?(Numeric) ? line[:cost] : nil,
        "tokens" => line[:total_tokens].is_a?(Integer) ? line[:total_tokens] : nil,
        "llm_attempts" => line[:llm_attempts], "started_at" => build[:at], "at" => line[:at], "journal" => state.path
      ).reject { |key, value| value.nil? && !KEPT_NIL.include?(key) }
    end

    # completed, passed, failed, truncated, declined and finish_reason
    def outcome(line, verdict)
      truncated = line[:truncated] == true || line[:finish_reason] == "max_tokens"
      base = {"completed" => false, "truncated" => truncated, "declined" => false, "finish_reason" => line[:finish_reason]}
      case line[:event]
      when "task_declined"
        base.merge("declined" => true, "passed" => nil, "failed" => false)
      when "task_succeeded"
        if truncated
          base.merge("passed" => false, "failed" => true, "verdict_source" => "no answer")
        elsif verdict.nil?
          base.merge("completed" => true, "passed" => nil, "failed" => false)
        else
          base.merge("completed" => true, "passed" => verdict[:passed], "failed" => !verdict[:passed], "verdict_source" => verdict[:source])
        end
      else
        base.merge("passed" => false, "failed" => true, "verdict_source" => "no answer")
      end
    end

    def entry(id, composition, pairs)
      trials = pairs.map(&:last)
      runs = trials.reject { |t| t["declined"] || t["passed"].nil? }
      tokens = trials.filter_map { |t| t["tokens"] }
      costs = trials.filter_map { |t| t["cost"] }
      Entry.new(
        composition_id: id, composition: Composition.from_h(composition || {}),
        runs: runs.size, successes: runs.count { |t| t["passed"] == true }, failures: runs.count { |t| t["passed"] == false },
        declines: trials.count { |t| t["declined"] },
        evaluated: runs.count { |t| t["completed"] }, unjudged: trials.count { |t| t["completed"] && t["passed"].nil? },
        truncated: trials.count { |t| t["truncated"] },
        tokens: tokens.empty? ? nil : tokens.sum, cost: costs.empty? ? nil : costs.sum,
        last_seen: trials.map { |t| t["at"].to_s }.max, trial_ids: pairs.map(&:first)
      )
    end

    # task id => {passed:, source:} from the journal's own trial_record lines
    def journal_verdicts(state)
      Array(state.events).each_with_object({}) do |event, verdicts|
        record = event[:record] if event[:event] == "trial_record"
        next unless record.is_a?(Hash) && record[:scored] && record[:trial_id]

        verdicts[record[:trial_id].to_s] = {passed: record[:passed] == true, source: "trial judge"}
      end
    end

    # task id => {passed:, source:}: passed only if every trial for it passed
    def evaluation_verdicts(report)
      return {} unless report

      Array(report.trials).each_with_object({}) do |trial, verdicts|
        task_id = trial_task_id(trial)
        next unless task_id

        passed = verdicts.fetch(task_id, {passed: true})[:passed] && trial.passed?
        verdicts[task_id] = {passed: passed, source: "evaluation"}
      end
    end

    def trial_task_id(trial)
      test_case = trial.test_case
      metadata = test_case.respond_to?(:metadata) ? test_case.metadata.to_h : {}
      (metadata["task_id"] || metadata[:task_id] || test_case.name)&.to_s
    end
  end
end
