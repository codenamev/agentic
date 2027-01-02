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
  # Outcomes are kept apart ({Outcome}): completed, passed, failed,
  # truncated, errored and declined. A whole answer counts as a success
  # only when a verdict source (a trial judge, assertions or an evaluation
  # report) says it passed, and as a failure when one says it didn't. A
  # completed attempt nothing judged is unjudged and moves no score. So
  # does an errored one (a rejected request, an outage, a pause for a
  # person): the model gave no answer to judge. A reply cut off by the
  # output limit, a refusal or an unparseable reply is a failure.
  # A person's no (a decline) is counted, but is not a run.
  #
  # A verdict only recommends. A composition is promoted for its signature
  # only while a person's approval ({#approve}) of such a verdict is in
  # force ({#record_verdict}, {Standing#promotion}), since ADR-027 allows no
  # automatic promotion until E8 and E7 pass. Scores and health breakers are
  # shown, and never change what runs. A verdict rests on judged trials the
  # ledger holds and on a plan the ledger stored before them.
  #
  # The ledger is one JSON file, by default next to the agent store. Every
  # change happens under an exclusive flock on `<path>.lock` and lands by
  # rename. A ledger written before 0.6 (format 1, stored increments) is
  # read as legacy, unjudged evidence: kept, never counted, and cleared by
  # `agentic ledger reset`. The first write over one copies the file as it
  # was to {#legacy_backup_path}, so 0.5 can be restored by a rename.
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

    # Trial fields a later fold may change
    VERDICT_FIELDS = %w[passed failed verdict_source].freeze

    # Trial fields that say where a record came from, or why its judge's
    # result doesn't count, not what happened
    PROVENANCE_FIELDS = %w[journal recorded_at set_aside].freeze

    # One composition's totals within a signature, computed from its trials
    # @!attribute [r] composition_id
    #   @return [String]
    # @!attribute [r] composition
    #   @return [Composition]
    # @!attribute [r] runs
    #   @return [Integer] successes + failures: judged answers and truncated replies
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
    # @!attribute [r] set_aside
    #   @return [Integer] runs a trial judge scored whose result isn't
    #     counted, because the trial isn't one its run registered (each
    #     trial's "set_aside" gives the "reason" and the result, "passed");
    #     they move no score, and aren't among the unjudged
    # @!attribute [r] truncated
    #   @return [Integer] runs cut off by the output limit
    # @!attribute [r] errored
    #   @return [Integer] attempts the model gave no usable answer in (a
    #     rejected request, an outage, a pause for a person, ...); they move
    #     no score
    # @!attribute [r] tokens
    #   @return [Integer, nil] total tokens over trials that reported them
    # @!attribute [r] cost
    #   @return [Float, nil] USD over trials RubyLLM could price; nil if none
    # @!attribute [r] last_seen
    #   @return [String, nil] ISO 8601 time of its latest trial
    # @!attribute [r] trial_ids
    #   @return [Array<String>] the trials the totals were computed from
    # @!attribute [r] last_model
    #   @return [String, nil] the model that answered its latest trial that
    #     got an answer. A failed call only names the model it asked for
    # @!attribute [r] breaker
    #   @return [Hash, nil] when its latest attempts all errored, at least
    #     LegacyConfiguration#breaker_threshold of them, the last within
    #     LegacyConfiguration#breaker_cooldown seconds: "error_types", "count"
    #     and "since". nil when closed: another outcome, a manual reset
    #     ({CompositionLedger#reset_breaker}) or the cooldown closes it, and
    #     one more error after the cooldown opens it again. A pause for a
    #     person (ADR-023) is their turn, not a fault, and doesn't count.
    #     Attempts are ordered by when they happened, not when they were
    #     folded, and a trial run's don't count: they say nothing about
    #     production. An open breaker holds an approved composition back, in
    #     favour of the default, and is an alert on any other
    Entry = Data.define(:composition_id, :composition, :runs, :successes, :failures, :declines, :evaluated,
      :unjudged, :set_aside, :truncated, :errored, :tokens, :cost, :last_seen, :trial_ids, :last_model, :breaker) do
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
    # @!attribute [r] approvals
    #   @return [Array<Hash>] people's approvals ("id", "composition_id",
    #     "verdict_id", "by", "approved_at"), oldest first
    # @!attribute [r] counted
    #   @return [Array<String>] ids of the verdicts whose judge is listed in
    #     the configuration (LegacyConfiguration#judges); only these count
    Standing = Data.define(:signature, :entries, :verdicts, :approvals, :counted) do
      # The verdicts that recommend a composition, one per candidate, oldest
      # first: its latest counted verdict, when that is an unexpired promote.
      # Only valid verdicts by a listed judge count (an outside item:
      # LegacyConfiguration#judges); a verdict by any other judge neither
      # recommends nor revokes, and one whose judge is taken off the list has
      # to be proved again (ADR-027 point 5). A tally recommends nothing.
      # @param now [Time]
      # @return [Array<Verdict>]
      def recommendations(now = Time.now)
        latest.values.select { |verdict| verdict.promotes?(now) }.sort_by { |verdict| verdicts.index(verdict) }
      end

      # The most recent of {#recommendations}. It changes nothing by itself:
      # until E8 and E7 pass, a person approves any change to the running
      # composition (ADR-027 Phase 2). See {#promotion}.
      # @param now [Time]
      # @return [Verdict, nil]
      def recommendation(now = Time.now)
        recommendations(now).last
      end

      # The verdict the latest approval cites ({CompositionLedger#approve}),
      # while that approval is in force. It stays in force until its verdict
      # expires or stops counting, or a later counted verdict on the same
      # candidate disagrees (a reject or an inconclusive). That ends it for
      # good: if a still later one promotes again, a person approves again.
      # A later verdict that agrees, or one on another candidate, doesn't end
      # it: a person changes what runs by approving something else. Doing so
      # replaces the approval before it, which never comes back by itself.
      # @param now [Time]
      # @return [Verdict, nil]
      def promotion(now = Time.now)
        approvals.last && in_force(approvals.last, now)
      end

      # @param approval [Hash]
      # @param now [Time]
      # @return [Verdict, nil] the verdict it cites, while it is in force
      def in_force(approval, now = Time.now)
        verdict = verdicts.find { |v| v.id == approval["verdict_id"] && v.candidate == approval["composition_id"] }
        return nil unless verdict && counts?(verdict) && verdict.promotes?(now)

        later = verdicts.drop(verdicts.index(verdict) + 1).select { |v| v.candidate == verdict.candidate && counts?(v) }
        verdict if later.all? { |v| v.outcome == "promote" }
      end

      # @param verdict [Verdict]
      # @return [Hash, nil] the approval that cites this verdict
      def approval_of(verdict)
        approvals.reverse.find { |a| a["verdict_id"] == verdict.id && a["composition_id"] == verdict.candidate }
      end

      # @param verdict [Verdict]
      # @return [Boolean] whether it is valid and its judge is listed
      def counts?(verdict)
        verdict.valid && counted.include?(verdict.id)
      end

      # @return [String, nil] the promoted (approved) composition's id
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

      private

      # candidate => its latest counted verdict
      def latest
        verdicts.select { |verdict| counts?(verdict) }.group_by(&:candidate).transform_values(&:last)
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
    # @param configuration [LegacyConfiguration, nil] whose judges count
    #   (LegacyConfiguration#judges); nil reads Agentic.configuration on
    #   every lookup
    def initialize(path: self.class.default_path, configuration: nil)
      @path = File.expand_path(path)
      @configuration = configuration
    end

    # Records a replayed journal's attempts as trials: one per attempt that
    # ran under an agent_built entry and belongs to a finished plan (a torn
    # run's tail is left out). Every attempt is its own trial, so a failure
    # before a retry's success is kept.
    #
    # Folding again is safe: trials are keyed by the attempt's stable id, so
    # nothing is counted or charged twice. A later fold may change only a
    # trial's verdict fields ("passed", "failed", "verdict_source"): one
    # carrying a verdict source re-scores the trials it judges, and one
    # without never un-judges a trial. A fold whose attempt under a
    # recorded id differs in anything else (its outcome, composition, task,
    # cost) leaves the trial as it was and is kept in {#conflicts}.
    #
    # A trial is charged to the composition its journal recorded, with the
    # id recomputed from that composition (a claimed id that differs is
    # kept as "claimed_composition_id"). An attempt with no agent_built of
    # its own (a build that failed) is charged to none.
    #
    # Verdict sources: trial_record lines (the trial runner's judge), then
    # the evaluation report. A trial_record counts only for a trial the
    # ledger expects: one a run registered before it started
    # ({#register_run}), with the composition, slot and task it was
    # scheduled with, while the run is open. Files next to a journal prove
    # nothing. The judge outranks an evaluation.
    #
    # @param state [ExecutionJournal::ReplayedState] a replayed journal
    # @param evaluation [RubyLLM::Evaluation::Report, nil] optional. Each
    #   trial names a task id (its case's metadata "task_id", else the case
    #   name); a completed attempt of that task passes only if all its
    #   trials passed.
    # @return [Array<String>] ids of the trials this call added or re-scored
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def fold(state, evaluation: nil)
      evaluated = evaluation_verdicts(evaluation)

      update do |data|
        judged = {judge: journal_verdicts(state), evaluation: evaluated}
        forgotten = data["forgotten"].to_h { |id| [id, true] }
        (state.attempts || []).filter_map do |attempt|
          next if forgotten[attempt.id]

          record = trial_record(data, state, attempt, judged)
          next unless record

          record = refold(data, JSON.parse(JSON.generate(record)))
          next if record.nil? || data["trials"][attempt.id] == record

          data["trials"][attempt.id] = record
          attempt.id
        end
      end
    end

    # @param trial_ids [Array<String>] trials, as {#fold} returns them
    # @return [Boolean] whether no verdict source judged any of their
    #   answers (a trial judge or an evaluation), so none can raise a score
    def unjudged?(trial_ids)
      trials = read["trials"]
      trial_ids.none? { |id| trials.dig(id, "completed") && !trials.dig(id, "passed").nil? }
    end

    # @return [Array<Hash>] folds that tried to change a recorded trial's
    #   evidence ("id", "journal", "fields"); the trial was left as it was
    def conflicts
      read["conflicts"]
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

    # Registers a trial run before any of its trials start: the trials it
    # scheduled, and the plan it runs under. Only these can be judged by the
    # trial judge ({#fold}), so a journal planted later, or a run directory
    # someone made, is no evidence.
    # @param run_id [String]
    # @param plan [AnalysisPlan] one the ledger holds ({#record_plan})
    # @param trials [Hash{String=>Hash}] trial id => "composition_id",
    #   "signature", "case" (the suite task) and, when it names one, the
    #   task's "source"
    # @return [Hash] the registration
    # @raise [ArgumentError] for a run id already registered, or a plan the
    #   ledger doesn't hold
    def register_run(run_id, plan:, trials:)
      update do |data|
        raise ArgumentError, "run #{run_id} is already registered" if data["runs"].key?(run_id)
        raise ArgumentError, "record the plan before registering its run" unless data["plans"].key?(plan.sha256)

        data["runs"][run_id] = {"plan_sha256" => plan.sha256, "registered_at" => now, "closed_at" => nil, "trials" => trials}
      end
    end

    # Closes a registered run: a trial of it that wasn't folded by now stays
    # unjudged
    # @param run_id [String]
    # @return [void]
    def close_run(run_id)
      update { |data| data["runs"].fetch(run_id)["closed_at"] ||= now }
      nil
    end

    # Records a verdict (ADR-027 points 4 and 8). The ledger assigns its id
    # and decided_at; a caller's are ignored, so no verdict overwrites
    # another. A verdict counts only when its judge is listed in the
    # configuration (LegacyConfiguration#judges; see Standing#recommendation).
    # It is recorded invalid, so it decides nothing, when:
    # * it cites no trials, or trials the ledger doesn't hold;
    # * a cited trial ran neither its current nor its candidate
    #   composition, or comes from another slot, or wasn't judged (one the
    #   model didn't answer or the judge couldn't score is missing, and allowed);
    # * none of its trials ran the candidate;
    # * it doesn't name its judge, or the model identity the candidate ran
    #   on (model["candidate"]: requested, provider, host, ...);
    # * its plan isn't in the ledger ({#record_plan}), doesn't match its
    #   hash or date, or the ledger received it after its first trial (by
    #   the ledger's own clock, each trial's "recorded_at");
    # * its plan is looser than the configuration allows
    #   (LegacyConfiguration#proof_limits), or it holds for longer;
    # * it names no current composition, or its trials aren't the plan's: a
    #   run registered under that plan ({#register_run}) scheduled each of
    #   them, and they reach the plan's sample ("verdict_trials"), with no
    #   more errors per composition than it allows ("max_errors");
    # * its outcome isn't the one the plan's decision rule gives on the
    #   trials it cites: the ledger recomputes it (Trials::Statistics, with
    #   the plan's seed);
    # * its outcome doesn't survive its missing (errored) trials
    #   (Trials::Statistics.missing_problem);
    # * its trials, its plan or its judge aren't what the trials' journals say
    #   ({JournalCheck}), or a journal is gone.
    # @param verdict [Verdict]
    # @return [Verdict] the verdict as recorded
    # @raise [ArgumentError] for a verdict with no candidate, no signature
    #   or no expiry, or one that limits its uses (not enforced: verdicts
    #   expire by date)
    def record_verdict(verdict)
      check_verdict_shape!(verdict)
      update do |data|
        assigned = verdict.to_h.merge("id" => "v-#{SecureRandom.uuid}", "decided_at" => now)
        recorded = Verdict.from_h(assigned).invalidate(*verdict_problems(data, verdict))
        before = standing_in(data, verdict.signature)
        data["verdicts"][recorded.id] = recorded.to_h
        warn_ended_approvals(before, standing_in(data, verdict.signature), recorded)
        recorded
      end
    end

    # The evidence for a signature, computed from its trials
    # @param signature [String]
    # @return [Standing, nil] nil when the ledger has no trials or verdicts for it
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def lookup(signature)
      standing_in(read, signature)
    end

    # Records a person's approval of the composition a verdict recommends
    # for a signature (ADR-027 Phase 2: no automatic promotion until E8
    # and E7 pass). The approval cites the verdict by id, and selection runs
    # the composition while it is in force ({Standing#promotion}). The
    # verdict is checked again first, as {#record_verdict} checked it, so the
    # run's journals must still be where they were.
    # `agentic ledger approve` calls this.
    # @param signature [String]
    # @param composition_id [String]
    # @param by [String] who approves
    # @param verdict_id [String, nil] the verdict the approver read; refused
    #   when another one recommends the composition by now
    # @return [Hash] the approval ("id", "signature", "composition_id",
    #   "verdict_id", "by", "approved_at")
    # @raise [ArgumentError] when no valid, unexpired promote recommends
    #   that composition for that signature (saying why), or no approver is
    #   named
    def approve(signature, composition_id, by:, verdict_id: nil)
      raise ArgumentError, "an approval names who approves (by:)" if by.to_s.strip.empty?

      update do |data|
        standing = standing_in(data, signature)
        verdict = standing&.recommendations&.find { |v| v.candidate == composition_id }
        unless verdict
          raise ArgumentError, "no valid, unexpired promote verdict recommends #{composition_id} for #{signature}#{why_not(standing, composition_id)}"
        end
        if verdict_id && verdict_id != verdict.id
          raise ArgumentError, "verdict #{verdict_id} doesn't recommend #{composition_id} any more: #{verdict.id} does. Read it, then approve that one"
        end

        # Checked again, from the journals up: the ledger may have been edited,
        # or its limits tightened, since the verdict was recorded
        problems = verdict_problems(data, verdict)
        raise ArgumentError, "verdict #{verdict.id} doesn't hold up: #{problems.join("; ")}" unless problems.empty?

        placed = data["compositions"].dig(composition_id, "parts") || []
        unless placed.empty?
          raise ArgumentError, "#{composition_id} can't run outside a trial: assembly has no place for its #{placed.map { |p| "#{p["kind"]} #{p["id"]}" }.join(", ")}. " \
            "Put that text in the agent's instructions or a capability, and prove that"
        end

        approval = {"id" => "a-#{SecureRandom.uuid}", "signature" => signature, "composition_id" => composition_id,
                    "verdict_id" => verdict.id, "by" => by.to_s.strip, "approved_at" => now}
        data["approvals"][approval["id"]] = approval
      end
    end

    # Closes a composition's health breaker by hand: the errored attempts
    # before now no longer count toward it
    # @param signature [String]
    # @param composition_id [String]
    # @param by [String] who reset it
    # @return [Hash] the reset ("signature", "composition_id", "by", "at",
    #   and the "trials" it covers)
    # @raise [ArgumentError] when the ledger has no trials of that
    #   composition for that signature, or no one is named
    def reset_breaker(signature, composition_id, by:)
      raise ArgumentError, "a reset names who made it (by:)" if by.to_s.strip.empty?

      update do |data|
        covered = data["trials"].select { |_, t| t["signature"] == signature && t["composition_id"] == composition_id }.keys
        raise ArgumentError, "the ledger has no trials of #{composition_id} for #{signature}" if covered.empty?

        reset = {"signature" => signature, "composition_id" => composition_id, "by" => by.to_s.strip, "at" => now, "trials" => covered}
        data["breaker_resets"] << reset
        reset
      end
    end

    # @param signature [String, nil] only this signature's
    # @return [Array<Hash>] approvals, oldest first
    def approvals(signature: nil)
      read["approvals"].values.select { |a| signature.nil? || a["signature"] == signature }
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

    # Where the pre-0.6 file is copied, as it was, the first time this
    # version writes over it. To go back to 0.5, move it back over
    # {#path}: 0.5 can't read format 2, and reports it as damaged.
    # @return [String]
    def legacy_backup_path
      "#{@path}.v1"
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
        data["approvals"].delete_if { |_, a| a["signature"] == signature }
        data["forgotten"] |= ids
        !(ids.empty? && verdicts.empty?)
      end
    end

    # Erases the whole ledger, legacy evidence included (a pre-0.6 file's
    # copy at {#legacy_backup_path} is left alone)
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
      {"format" => FORMAT, "compositions" => {}, "trials" => {}, "plans" => {}, "runs" => {}, "verdicts" => {}, "approvals" => {},
       "breaker_resets" => [], "forgotten" => [], "conflicts" => [], "legacy" => nil}
    end

    def configuration
      @configuration || Agentic.configuration
    end

    def standing_in(data, signature)
      trials = data["trials"].select { |_, t| t["signature"] == signature }
      verdicts = data["verdicts"].values.select { |v| v["signature"] == signature }
      return nil if trials.empty? && verdicts.empty?

      resets = data["breaker_resets"].select { |r| r["signature"] == signature }
      entries = trials.group_by { |_, t| t["composition_id"] }.to_h do |id, pairs|
        [id, entry(id, data["compositions"][id], pairs, resets.select { |r| r["composition_id"] == id })]
      end
      # In the order the ledger recorded them: a clock may step back
      verdicts = verdicts.map { |v| Verdict.from_h(v) }
      Standing.new(signature: signature, entries: entries, verdicts: verdicts,
        approvals: data["approvals"].values.select { |a| a["signature"] == signature },
        counted: verdicts.select { |v| configuration.judge_listed?(v.judge) }.map(&:id))
    end

    def now
      Time.now.utc.iso8601(3)
    end

    # Why no verdict recommends a composition, for the person approving it
    def why_not(standing, composition_id)
      verdict = standing&.verdicts&.reverse&.find { |v| v.candidate == composition_id }
      return ": it has no verdict" unless verdict
      return ": verdict #{verdict.id} is invalid (#{verdict.invalid_reasons.join("; ")})" unless verdict.valid
      return ": verdict #{verdict.id}'s judge isn't listed in the configuration (c.judges), so it doesn't count" unless standing.counts?(verdict)
      return ": verdict #{verdict.id} has expired" if verdict.expired?

      ": verdict #{verdict.id} says #{verdict.outcome}"
    end

    # A verdict that ends an approval says so: what runs changes with it
    def warn_ended_approvals(before, after, verdict)
      return unless before

      before.approvals.last(1).each do |approval|
        next unless before.in_force(approval) && !after.in_force(approval)

        Agentic.logger.warn("Ledger: approval #{approval["id"]} by #{approval["by"]} of #{approval["composition_id"]} is no longer in force: " \
          "verdict #{verdict.id} says #{verdict.outcome}")
      end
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
       "were set aside (see each trial's set_aside)" => ->(t) { t["passed"].nil? && t["set_aside"] },
       "were not judged" => ->(t) { t["passed"].nil? && !missing?(t) && !t["set_aside"] }}.each do |reason, bad|
        n = held.count(&bad)
        problems << "#{n} of its trials #{reason}" if n.positive?
      end
      problems << "none of its trials ran the candidate" if held.none? { |t| t["composition_id"] == verdict.candidate }
      problems << "it doesn't name the candidate's model identity" unless verdict.model["candidate"].is_a?(Hash)
      problems << "it doesn't name its judge" if verdict.judge.empty?
      problems.concat(configuration.proof_limits.validity_problems(time(verdict.validity["expires_at"])))
      problems.concat(plan_problems(data, verdict, held))
      problems.concat(JournalCheck.new(verdict, held).problems)
    end

    # The outcome a verdict claims must be the one its plan's rule gives on
    # the trials it cites, and they must cover the planned sample
    def derived_problems(data, stored, verdict, held)
      problems = configuration.proof_limits.problems(stored)
      return problems << "it names no current composition" if verdict.current.to_s.empty?

      other = held.count { |t| data["runs"].dig(t["run_id"], "plan_sha256") != stored["sha256"] }
      return problems << "#{other} of its trials weren't scheduled under its plan" if held.empty? || other.positive?

      planned = stored["sample_size"].to_h["verdict_trials"]
      return problems << "its plan doesn't say how many trials a verdict rests on" unless planned.is_a?(Integer)

      problems << "it cites #{held.size} trials; its plan needs #{planned}" if held.size < planned
      problems.concat(error_problems(held, stored["decision_rule"].to_h["max_errors"].to_f))
      problems.concat(outcome_problems(verdict, held, stored))
    end

    def error_problems(held, limit)
      held.group_by { |t| t["composition_id"] }.filter_map do |id, trials|
        lost = trials.count { |t| missing?(t) }
        "#{lost} of #{trials.size} trials of #{id} got no answer or no score, above its plan's #{(limit * 100).round(1)}%" if lost.fdiv(trials.size) > limit
      end
    end

    # A trial that is no evidence either way: the model didn't answer, or the
    # judge couldn't score the answer of a trial its run scheduled
    def missing?(trial)
      trial["errored"] || (trial["completed"] && trial["passed"].nil? && !trial["run_id"].nil? && !trial["set_aside"])
    end

    def outcome_problems(verdict, held, stored)
      derived = derived_verdict(verdict, held, stored["decision_rule"].to_h, stored["sample_size"].to_h["seed"])
      claimed = verdict.valid ? verdict.outcome : (verdict.statistics["test_outcome"] || verdict.outcome)
      return ["its outcome (#{claimed}) isn't what its plan's rule gives on its trials (#{derived["outcome"]})"] unless derived["outcome"] == claimed

      fewest = configuration.proof_limits.min_tasks
      few = "both versions ran #{derived["tasks"]} tasks, below the limit of #{fewest}" if derived["tasks"] + derived["missing"].to_i < fewest
      [Trials::Statistics.missing_problem(derived), few].compact - verdict.invalid_reasons
    end

    # The decision rule's verdict on the cited trials, the way the trial
    # runner computed it. A rule that states no alpha proves nothing (0)
    def derived_verdict(verdict, held, rule, seed)
      records = held.map do |t|
        {"condition_id" => t["composition_id"], "task_id" => t["case"], "passed" => t["passed"] == true, "missing" => missing?(t),
         "source" => t["source"]}
      end
      conditions = [verdict.current, verdict.candidate].map { |id| Trials::Design::Condition.new(id: id, levels: {}) }
      stats = Trials::Statistics.new(records, conditions: conditions, factors: [], seed: Integer(seed || 0), resamples: 0)
      stats.verdict(current: verdict.current, candidate: verdict.candidate, min_gain: rule["min_gain"].to_f, alpha: rule["alpha"].to_f,
        rule: rule["rule"] || "default")
    end

    # A verdict's plan must be the one the ledger stored before its first trial
    def plan_problems(data, verdict, held)
      stored = data["plans"][verdict.plan["sha256"].to_s]
      return ["its plan is not in the ledger"] unless stored
      return ["its stored plan doesn't match its hash"] unless AnalysisPlan.from_h(stored).sha256 == verdict.plan["sha256"]
      return ["its plan's date doesn't match the stored plan"] unless stored["created_at"] == verdict.plan["created_at"]

      # The ledger's own clock on both sides: when it received the plan, and
      # when it first received each trial (a journal's timestamps are its
      # writer's claim)
      first = held.filter_map { |t| time(t["recorded_at"]) }.min
      planned = time(stored["recorded_at"])
      return ["its plan has no readable date"] if planned.nil? || time(stored["created_at"]).nil?
      return ["its plan was written after its first trial"] if first.nil? || planned >= first

      derived_problems(data, stored, verdict, held)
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

    # Read-modify-write under an exclusive lock, landing by rename. The
    # first write over a pre-0.6 file copies it to {#legacy_backup_path}.
    def update
      FileUtils.mkdir_p(File.dirname(@path))
      File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o644) do |lock|
        lock.flock(File::LOCK_EX)
        data = read
        result = yield data
        back_up_legacy
        write(data)
        result
      end
    end

    # Keeps the pre-0.6 file as it was before the first format 2 write, so
    # going back to 0.5 is a rename, not a reset
    def back_up_legacy
      return if File.exist?(legacy_backup_path) || !File.exist?(@path)

      raw = JSON.parse(File.read(@path))
      return unless legacy?(raw)

      FileUtils.cp(@path, legacy_backup_path)
      Agentic.logger.info("Ledger: kept the pre-0.6 #{@path} as #{legacy_backup_path} before writing format #{FORMAT}")
    rescue JSON::ParserError
      nil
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
      return nil unless build && build[:signature] && build[:composition] && attempt.plan_id

      composition = Composition.from_h(build[:composition])
      id = composition.id
      data["compositions"][id] ||= JSON.parse(JSON.generate(composition.to_h))
      line = attempt.outcome
      run_id, scheduled = registration(data, attempt, id)
      scored = judge_verdict(data, attempt, judged[:judge], run_id)
      verdict = scored || judged[:evaluation][attempt.task_id]
      Outcome.classify(line, verdict).merge(
        "id" => attempt.id, "plan_id" => attempt.plan_id, "task_id" => attempt.task_id, "attempt" => attempt.number,
        "signature" => build[:signature], "composition_id" => id,
        "run_id" => run_id, "case" => scheduled&.fetch("case", nil), "source" => scheduled&.fetch("source", nil),
        "set_aside" => (set_aside(data, attempt, id, judged[:judge], run_id) unless scored),
        "answered" => (false if line[:answered] == false),
        "claimed_composition_id" => (build[:composition_id] if build[:composition_id] && build[:composition_id] != id),
        "chosen_by" => build[:chosen_by],
        "parts_mismatch" => build[:parts_mismatch] == true, "requested_composition_id" => build[:requested_composition_id],
        "model" => line[:model], "cost" => line[:cost].is_a?(Numeric) ? line[:cost] : nil,
        "tokens" => line[:total_tokens].is_a?(Integer) ? line[:total_tokens] : nil,
        "llm_attempts" => line[:llm_attempts], "started_at" => build[:at], "at" => line[:at], "journal" => state.path
      ).reject { |key, value| value.nil? && !KEPT_NIL.include?(key) }
    end

    # An attempt in the shape the trial runner writes: its line, task and
    # plan all carry the trial's id
    def trial_built?(attempt)
      attempt.build[:chosen_by] == "trial" && attempt.id == attempt.task_id && attempt.plan_id == attempt.task_id
    end

    # The registered run that scheduled this attempt, and what it scheduled
    # ({#register_run}); nil for any other attempt, or one that isn't what
    # was scheduled under its id. A trial the ledger held before the run was
    # registered can't be one the run started, so it isn't either
    # @return [Array(String, Hash), nil]
    def registration(data, attempt, composition_id)
      return nil unless trial_built?(attempt)

      held = data["trials"][attempt.id]
      return nil if held && held["run_id"].nil? # it arrived before its run was registered: never the run's

      run_id, run = data["runs"].find { |_, r| r["trials"].key?(attempt.id) }
      scheduled = run && run["trials"][attempt.id]
      return nil unless scheduled && scheduled["composition_id"] == composition_id && scheduled["signature"] == attempt.build[:signature]

      [run_id, scheduled]
    end

    # The trial judge's verdict on a scheduled trial. Once the run is closed
    # it is read only for a trial the judge already scored, where it can
    # change nothing but show up as a conflict
    def judge_verdict(data, attempt, verdicts, run_id)
      return nil unless run_id
      return nil if data["runs"][run_id]["closed_at"] && data["trials"].dig(attempt.id, "verdict_source") != "trial judge"

      verdict = verdicts[attempt.id]
      verdict if verdict && verdict[:run_id] == run_id
    end

    # Why a result its journal says a trial judge gave isn't counted, and
    # what it was; nil when the journal claims none, or isn't a trial's (a
    # trial_record line in a runtime journal is no judge's)
    # @return [Hash{String=>Object}, nil] "reason" and "passed"
    def set_aside(data, attempt, composition_id, verdicts, run_id)
      claimed = verdicts[attempt.task_id] if trial_built?(attempt)
      claimed && {"reason" => set_aside_reason(data, attempt, composition_id, run_id), "passed" => claimed[:passed]}
    end

    def set_aside_reason(data, attempt, composition_id, run_id)
      return data["runs"][run_id]["closed_at"] ? "its run had closed when it arrived" : "its result names another run" if run_id

      run = data["runs"].each_value.find { |r| r["trials"].key?(attempt.id) }
      held = data["trials"][attempt.id]
      return "no run had registered it when it arrived" if run.nil? || (held && held["run_id"].nil?)

      scheduled = run["trials"][attempt.id]
      return "it ran #{composition_id}, and its run registered #{scheduled["composition_id"]}" if scheduled["composition_id"] != composition_id

      "it ran for #{attempt.build[:signature]}, and its run registered #{scheduled["signature"]}"
    end

    # The record to keep for a trial that may already be held: only its
    # The record to keep for a trial that may already be held: only its
    # verdict fields may change, and a fold without a verdict never
    # un-judges it. nil (and a conflict kept) when anything else differs.
    def refold(data, record)
      existing = data["trials"][record["id"]]
      return record.merge("recorded_at" => now) unless existing

      fixed = ->(trial) { trial.except(*VERDICT_FIELDS, *PROVENANCE_FIELDS) }
      changed = (existing.keys | record.keys).reject { |key| existing[key] == record[key] } - VERDICT_FIELDS - PROVENANCE_FIELDS
      return conflict(data, record, changed) unless fixed.call(existing) == fixed.call(record)
      return existing if record["passed"].nil?

      # Once the trial judge has scored a trial, only it decided: no
      # evaluation, and no other journal claiming its id, changes that
      if existing["verdict_source"] == "trial judge" && existing.slice(*VERDICT_FIELDS) != record.slice(*VERDICT_FIELDS)
        return conflict(data, record, VERDICT_FIELDS)
      end

      existing.merge(record.slice(*VERDICT_FIELDS))
    end

    # Keeps a fold that would change a recorded trial; returns nil
    def conflict(data, record, fields)
      entry = {"id" => record["id"], "journal" => record["journal"], "fields" => fields.sort}
      unless data["conflicts"].include?(entry)
        data["conflicts"] << entry
        Agentic.logger.warn("Ledger: #{record["journal"]} changes trial #{record["id"]} (#{fields.sort.join(", ")}); kept the recorded trial")
      end
      nil
    end

    def entry(id, composition, pairs, resets = [])
      covered = resets.flat_map { |r| Array(r["trials"]) }.to_h { |trial_id| [trial_id, true] }
      trials = pairs.map(&:last)
      ordered = trials.each_with_index.sort_by { |t, index| [attempted_at(t), index] }.map(&:first)
      runs = trials.reject { |t| t["declined"] || t["passed"].nil? }
      tokens = trials.filter_map { |t| t["tokens"] }
      costs = trials.filter_map { |t| t["cost"] }
      Entry.new(
        composition_id: id, composition: Composition.from_h(composition || {}),
        runs: runs.size, successes: runs.count { |t| t["passed"] == true }, failures: runs.count { |t| t["passed"] == false },
        declines: trials.count { |t| t["declined"] },
        evaluated: runs.count { |t| t["completed"] }, unjudged: trials.count { |t| t["completed"] && t["passed"].nil? && !t["set_aside"] },
        set_aside: trials.count { |t| t["passed"].nil? && t["set_aside"] },
        truncated: trials.count { |t| t["truncated"] }, errored: trials.count { |t| t["errored"] },
        tokens: tokens.empty? ? nil : tokens.sum, cost: costs.empty? ? nil : costs.sum,
        last_seen: trials.map { |t| t["at"].to_s }.max, trial_ids: pairs.map(&:first),
        last_model: ordered.reverse.find { |t| t["model"] && (t["completed"] || t["truncated"]) }&.fetch("model"), breaker: breaker(ordered.reject { |t| covered[t["id"]] || t["chosen_by"] == "trial" })
      )
    end

    # The open health breaker of a composition's trials, oldest first, or
    # nil ({Entry#breaker})
    def breaker(recent)
      streak = recent.reject { |t| Outcome.pause?(t["error_type"]) }.reverse.take_while { |t| t["errored"] }
      return nil if streak.size < configuration.breaker_threshold

      return nil if Time.now - attempted_at(streak.first) > configuration.breaker_cooldown

      {"error_types" => streak.map { |t| t["error_type"].to_s }.uniq.sort, "count" => streak.size, "since" => attempted_at(streak.last).utc.iso8601(3)}
    end

    # When an attempt happened: its journal's word, but never later than the
    # ledger received it (a fast clock, or a line that says so)
    def attempted_at(trial)
      received = time(trial["recorded_at"]) || Time.at(0)
      [time(trial["at"]) || received, received].min
    end

    # trial id => {passed:, source:, run_id:} from a journal's trial_record
    # lines; {#judge_verdict} decides which of them count
    def journal_verdicts(state)
      Array(state.events).each_with_object({}) do |event, verdicts|
        record = event[:record] if event[:event] == "trial_record"
        next unless record.is_a?(Hash) && record[:scored] && record[:trial_id]

        verdicts[record[:trial_id].to_s] = {passed: record[:passed] == true, source: "trial judge", run_id: record[:run_id].to_s}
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
