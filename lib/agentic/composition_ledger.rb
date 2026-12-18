# frozen_string_literal: true

require "json"
require "fileutils"
require "securerandom"
require "time"

module Agentic
  # What survived: journals folded into scores per composition, grouped by
  # signature (ADR-025 point 4). Selection reads it
  # (EvidenceCompositionStrategy); people read and edit it with
  # `agentic ledger`.
  #
  # The ledger is one JSON file, by default next to the agent store
  # (`<agent_store_path>/../ledger.json`). Every change happens under an
  # exclusive flock on `<path>.lock` and lands by writing a temp file and
  # renaming it over the ledger, so a reader never sees half a ledger and two
  # folding processes never lose each other's runs.
  #
  # Scores are smoothed success rates, (successes + 1) / (runs + 2), so an
  # untried composition sits at 0.5. A composition is promoted for its
  # signature when it has the best score among those with at least
  # +min_runs+ runs, and that score beats the untried prior (0.5): a
  # composition that has only lost is never promoted just for being the one
  # that ran.
  #
  # Declines (a person said no to a tool call) are counted, but are not runs:
  # a person's no is not evidence that the composition can't do the job.
  #
  # @example Fold a journal and read the standing of a slot
  #   ledger = Agentic::CompositionLedger.new
  #   ledger.fold(Agentic::ExecutionJournal.replay(path: "run.jsonl"))
  #   ledger.lookup("writer:text_generation").promoted # => Entry or nil
  class CompositionLedger
    # Layout version written into the file
    FORMAT = 1

    # Score of a composition with no runs
    UNTRIED_SCORE = 0.5

    # One composition's record within a signature
    # @!attribute [r] composition_id
    #   @return [String]
    # @!attribute [r] composition
    #   @return [Composition]
    # @!attribute [r] runs
    #   @return [Integer] successes + failures
    # @!attribute [r] successes
    #   @return [Integer]
    # @!attribute [r] failures
    #   @return [Integer]
    # @!attribute [r] declines
    #   @return [Integer]
    # @!attribute [r] evaluated
    #   @return [Integer] runs whose success an evaluation decided
    # @!attribute [r] tokens
    #   @return [Integer, nil] total tokens over runs that reported them
    # @!attribute [r] cost
    #   @return [Float, nil] USD over runs RubyLLM could price; nil if none
    # @!attribute [r] last_seen
    #   @return [String, nil] ISO 8601 time of the last fold that touched it
    Entry = Data.define(:composition_id, :composition, :runs, :successes, :failures, :declines, :evaluated, :tokens, :cost, :last_seen) do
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
    # @!attribute [r] promoted_id
    #   @return [String, nil] the promoted composition's id
    # @!attribute [r] promoted_at
    #   @return [String, nil] when it was promoted (ISO 8601)
    Standing = Data.define(:signature, :entries, :promoted_id, :promoted_at) do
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

    # @return [Integer] runs a composition needs before it can be promoted
    attr_reader :min_runs

    # @param path [String] the ledger file (created on first write)
    # @param min_runs [Integer] runs a composition needs before promotion
    # @raise [ArgumentError] unless min_runs is a positive Integer
    def initialize(path: self.class.default_path, min_runs: 1)
      unless min_runs.is_a?(Integer) && min_runs >= 1
        raise ArgumentError, "min_runs must be a positive Integer, got #{min_runs.inspect}"
      end

      @path = File.expand_path(path)
      @min_runs = min_runs
    end

    # Adds a replayed journal's runs to the ledger: per task that has an
    # agent_built entry, its composition gains a success, failure or decline,
    # plus its tokens and cost. Idempotent by plan id: plans already folded
    # are skipped, so folding the same journal twice counts it once. Tasks
    # after a journal's last plan_completed (a torn run) are not folded.
    #
    # @param state [ExecutionJournal::ReplayedState] a replayed journal
    # @param evaluation [RubyLLM::Evaluation::Report, nil] optional. Each
    #   trial names a task id (its case's metadata "task_id", else the case
    #   name). A task the journal records as succeeded counts as a success
    #   only if all its trials passed; tasks without trials keep the plain
    #   outcome.
    # @return [Array<String>] the plan ids folded by this call
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def fold(state, evaluation: nil)
      verdicts = evaluation_verdicts(evaluation)

      update do |data|
        now = Time.now.utc.iso8601
        touched = []
        folded = (state.plans || {}).filter_map do |plan_id, task_ids|
          next if data["folded_plans"].include?(plan_id)

          task_ids.each do |task_id|
            signature = fold_task(data, state, task_id, verdicts, now)
            touched << signature if signature
          end
          data["folded_plans"] << plan_id
          plan_id
        end
        touched.uniq.each { |signature| promote(data["signatures"][signature], now) }
        folded
      end
    end

    # @param plan_id [String]
    # @return [Boolean] whether the plan's runs are already in the ledger
    def folded?(plan_id)
      read["folded_plans"].include?(plan_id)
    end

    # The evidence for a signature
    # @param signature [String]
    # @return [Standing, nil] nil when the ledger has no runs for it
    # @raise [Errors::LedgerDamagedError] when the file isn't a ledger
    def lookup(signature)
      record = read["signatures"][signature]
      record && standing(signature, record)
    end

    # @return [Array<String>] every signature with evidence, sorted
    def signatures
      read["signatures"].keys.sort
    end

    # Erases a signature's evidence. Plans already folded stay folded, so
    # refolding an old journal doesn't bring the evidence back.
    # @param signature [String]
    # @return [Boolean] whether there was anything to forget
    def forget(signature)
      update { |data| !data["signatures"].delete(signature).nil? }
    end

    # Erases the whole ledger, folded plan ids included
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
      {"format" => FORMAT, "folded_plans" => [], "signatures" => {}}
    end

    def read
      return empty unless File.exist?(@path)

      data = JSON.parse(File.read(@path))
      unless data.is_a?(Hash) && data["signatures"].is_a?(Hash) && data["folded_plans"].is_a?(Array)
        raise Errors::LedgerDamagedError.new(@path, "not a ledger")
      end

      data
    rescue JSON::ParserError => e
      raise Errors::LedgerDamagedError.new(@path, "unparseable JSON: #{e.message[0, 60]}")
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

    # @return [String, nil] the signature the task's run was added to
    def fold_task(data, state, task_id, verdicts, now)
      entry = (state.compositions || {})[task_id]
      return nil unless entry && entry[:signature]

      outcome = outcome_of(state, task_id, verdicts)
      return nil unless outcome

      composition = Composition.from_h(entry[:composition] || {})
      id = entry[:composition_id] || composition.id
      signature = (data["signatures"][entry[:signature]] ||= {"compositions" => {}, "promoted" => nil})
      record = (signature["compositions"][id] ||= new_record(composition, now))

      add_outcome(record, outcome, evaluated: verdicts.key?(task_id))
      add_usage(record, state, task_id)
      record["last_seen"] = now
      entry[:signature]
    end

    def new_record(composition, now)
      {"composition" => JSON.parse(JSON.generate(composition.to_h)), "runs" => 0, "successes" => 0,
       "failures" => 0, "declines" => 0, "evaluated" => 0, "tokens" => nil, "cost" => nil,
       "first_seen" => now, "last_seen" => now}
    end

    # :success, :failure, :decline, or nil for tasks with no final outcome
    # (paused for a human, or skipped)
    def outcome_of(state, task_id, verdicts)
      if state.completed_task_ids.include?(task_id)
        (verdicts.fetch(task_id, true) == false) ? :failure : :success
      elsif state.declined.key?(task_id)
        :decline
      elsif state.failed_task_ids.include?(task_id)
        :failure
      end
    end

    def add_outcome(record, outcome, evaluated:)
      case outcome
      when :success
        record["runs"] += 1
        record["successes"] += 1
      when :failure
        record["runs"] += 1
        record["failures"] += 1
      when :decline
        record["declines"] += 1
      end
      record["evaluated"] = record["evaluated"].to_i + 1 if evaluated && outcome != :decline
    end

    def add_usage(record, state, task_id)
      tokens = (state.tokens || {}).dig(task_id, :total_tokens)
      record["tokens"] = record["tokens"].to_i + tokens if tokens.is_a?(Integer)

      cost = (state.costs || {})[task_id]
      record["cost"] = record["cost"].to_f + cost if cost.is_a?(Numeric)
    end

    # Promotes the best composition with enough runs whose score beats the
    # untried prior; an incumbent keeps its place on a tie
    def promote(signature, now)
      eligible = signature["compositions"].select { |_, record| record["runs"] >= @min_runs }
      ranked = eligible.sort_by { |id, record| [-score_of(record), -record["runs"], id] }
      best_id, best = ranked.first
      incumbent_id = signature.dig("promoted", "composition_id")
      incumbent = eligible[incumbent_id]

      if best.nil? || score_of(best) <= UNTRIED_SCORE
        signature["promoted"] = nil
      elsif incumbent && score_of(incumbent) >= score_of(best)
        signature["promoted"]["score"] = score_of(incumbent)
      else
        signature["promoted"] = {"composition_id" => best_id, "promoted_at" => now, "score" => score_of(best)}
      end
    end

    def score_of(record)
      self.class.score(record["successes"], record["runs"])
    end

    def standing(signature, record)
      entries = record["compositions"].to_h do |id, stored|
        [id, Entry.new(
          composition_id: id,
          composition: Composition.from_h(stored["composition"] || {}),
          runs: stored["runs"].to_i, successes: stored["successes"].to_i, failures: stored["failures"].to_i,
          declines: stored["declines"].to_i, evaluated: stored["evaluated"].to_i,
          tokens: stored["tokens"], cost: stored["cost"], last_seen: stored["last_seen"]
        )]
      end
      Standing.new(signature: signature, entries: entries,
        promoted_id: record.dig("promoted", "composition_id"), promoted_at: record.dig("promoted", "promoted_at"))
    end

    # task id => whether every trial for it passed
    def evaluation_verdicts(report)
      return {} unless report

      Array(report.trials).each_with_object({}) do |trial, verdicts|
        task_id = trial_task_id(trial)
        verdicts[task_id] = verdicts.fetch(task_id, true) && trial.passed? if task_id
      end
    end

    def trial_task_id(trial)
      test_case = trial.test_case
      metadata = test_case.respond_to?(:metadata) ? test_case.metadata.to_h : {}
      (metadata["task_id"] || metadata[:task_id] || test_case.name)&.to_s
    end
  end
end
