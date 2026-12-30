# frozen_string_literal: true

require "json"
require "digest"
require "fileutils"
require "securerandom"
require "time" # Time#iso8601 - do not depend on another file loading it first

module Agentic
  # Durable, append-only journal of plan execution.
  #
  # Wires into PlanOrchestrator's lifecycle hooks and writes one JSON line
  # per event - locked, flushed, and fsynced - so a crashed or killed
  # process leaves a complete record of every task that started, finished,
  # or failed, and of what each success cost to obtain. LLM calls are the
  # expensive part of a plan; the journal is what lets you not pay for
  # them twice.
  #
  # @example Journal a plan and resume after a crash
  #   journal = Agentic::ExecutionJournal.new(path: "orders.journal.jsonl")
  #   orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
  #   # ... process dies mid-plan, rerun:
  #   state = Agentic::ExecutionJournal.replay(path: "orders.journal.jsonl")
  #   state.completed_task_ids # => tasks you already paid for
  #   state.outputs["task-1"]  # => their outputs, ready to reuse
  #
  # The journal is an authoritative record, one of ADR-027's outside items.
  # Today it is written in-process by the run it records (lifecycle hooks),
  # so it is not yet out of the candidate's reach; making it so is Phase 2.
  class ExecutionJournal
    # Replayed journal state: everything a resuming process needs to know
    ReplayedState = Struct.new(
      :plan_id, :status, :completed_task_ids, :failed_task_ids, :outputs, :failures, :events, :descriptions, :durations, :duration_samples, :damage,
      :tokens, :awaiting_human, :human_answers, :declined, :path, :models, :attempts, :plans, :costs
    ) do
      # @!attribute [r] costs
      #   @return [Hash{String=>Float}] task id => USD summed over its
      #     task_succeeded and task_failed lines that carried a cost (every
      #     priced attempt, retries and turns that paused for a person
      #     included; a repeated line counts once)
      # @!attribute [r] attempts
      #   @return [Array<Attempt>] every attempt in journal order: one per
      #     task_succeeded, task_failed or task_declined line, with the
      #     agent_built entry it ran under. A retry is a new attempt, so a
      #     failure before a success is kept (ADR-027 point 7).
      # @!attribute [r] plans
      #   @return [Hash{String=>Array<String>}] plan id => the task ids whose
      #     events came before that plan's plan_completed line. A journal
      #     appended to by several runs holds several plans; tasks after the
      #     last plan_completed (a torn run) belong to none.

      # @param task_id [String] A task id from this journal
      # @return [Boolean] True if the task is paused on an unanswered
      #   question (ADR-023)
      def awaiting_human?(task_id)
        awaiting_human.key?(task_id)
      end

      # @param task_id [String] A task id from this journal
      # @return [Boolean] True if a human answer was already recorded for
      #   the task - the claim check that stops a double submit
      def answered?(task_id)
        human_answers.key?(task_id)
      end

      # Token usage summed over every task_succeeded line that carried it.
      # nil when no line did (older journals, or runs that never reached an
      # LLM) - unknown is not zero, so it is never reported as zero.
      # @return [Integer, nil] Total tokens across recorded tasks
      def total_tokens
        totals = tokens.values.map { |t| t[:total_tokens] }.compact
        totals.empty? ? nil : totals.sum
      end

      # USD summed over every line that carried a cost. nil when none did:
      # unknown is not zero.
      # @return [Float, nil]
      def total_cost
        known = (costs || {}).values.compact
        known.empty? ? nil : known.sum
      end

      # Whether any lines were torn, mis-encoded, or shape-broken.
      # Tolerant replay salvages around damage and reports it here;
      # a recovery tool should check this and say so out loud.
      # @return [Boolean]
      def damaged?
        !damage.empty?
      end

      # Task durations keyed by description - the natural baseline source
      # for performance regression tooling
      # @return [Hash{String=>Float}] Description => seconds (latest wins)
      def durations_by_description
        durations
      end

      # A percentile over a task's recorded durations, for baselines that
      # resist single-run noise (a journal may hold many runs)
      # @param description [String] The task's description
      # @param percentile [Numeric] 0-100
      # @param last [Integer, nil] Consider only the most recent N samples
      # @return [Float, nil] The percentile duration, or nil if unrecorded
      def duration_percentile(description, percentile, last: nil)
        samples = duration_samples[description]
        return nil if samples.nil? || samples.empty?

        samples = samples.last(last) if last
        sorted = samples.sort
        rank = (percentile / 100.0) * (sorted.size - 1)
        lower = sorted[rank.floor]
        upper = sorted[rank.ceil]
        lower + (upper - lower) * (rank - rank.floor)
      end

      # @param key [String] A task id or a task description (descriptions
      #   act as idempotency keys across runs, since ids are per-run)
      # @return [Boolean] True if the journal records a success for the task
      def completed?(key)
        completed_task_ids.include?(key) || completed_descriptions.include?(key)
      end

      # Descriptions of every task the journal proves completed - the
      # resume set for a rerun, where task ids are freshly generated
      # @return [Array<String>]
      def completed_descriptions
        completed_task_ids.filter_map { |task_id| descriptions[task_id] }
      end
    end

    # One attempt at a task, as replay reads it (ADR-027 points 1 and 7)
    # @!attribute [r] id
    #   @return [String] the outcome line's event id: stable, so folding the
    #     same journal twice finds the same attempt
    # @!attribute [r] task_id
    #   @return [String]
    # @!attribute [r] number
    #   @return [Integer] 1 for a task's first attempt, 2 for its retry, ...
    # @!attribute [r] build
    #   @return [Hash, nil] the agent_built entry the attempt ran under (each
    #     entry serves one attempt); nil for agents assembly didn't pick, for
    #     an attempt whose build failed, and for journals before 0.5
    # @!attribute [r] outcome
    #   @return [Hash] the task_succeeded, task_failed or task_declined entry
    # @!attribute [r] plan_id
    #   @return [String, nil] the plan whose plan_completed line followed it;
    #     nil for a torn run
    Attempt = Data.define(:id, :task_id, :number, :build, :outcome, :plan_id) do
      # @return [String] "task_succeeded", "task_failed" or "task_declined"
      def event
        outcome[:event]
      end
    end

    # Lines that end an attempt
    OUTCOME_EVENTS = %w[task_succeeded task_failed task_declined].freeze

    # Events that describe one task and must carry a String task_id
    TASK_EVENTS = %w[agent_built task_succeeded task_failed task_started task_awaiting_human task_human_answered task_declined].freeze

    # @return [String] Absolute path of the journal file
    attr_reader :path

    # @return [Integer] Events per fsync (1 = every event is durable
    #   before record returns)
    attr_reader :fsync_every

    # @param path [String] Where to write the journal (created on first event)
    # @param fsync_every [Integer] Group-commit knob. 1 (the default) is
    #   the strong promise: a crash cannot unwrite what record returned
    #   from. n > 1 amortizes the fsync across n events for ~n-fold write
    #   throughput - AND a crash may lose up to n-1 acknowledged events.
    #   That is a different durability contract, not a faster same one;
    #   choose it only where your recovery story tolerates the gap.
    def initialize(path:, fsync_every: 1)
      unless fsync_every.is_a?(Integer) && fsync_every >= 1
        raise ArgumentError, "fsync_every must be a positive Integer, got #{fsync_every.inspect}"
      end

      @path = File.expand_path(path)
      @fsync_every = fsync_every
      @writes = 0
      @mutex = Mutex.new
      @agents = {}
      FileUtils.mkdir_p(File.dirname(@path))
    end

    # Lifecycle hooks for PlanOrchestrator, optionally chaining existing hooks
    # @param hooks [Hash] Hooks to invoke after journaling (e.g. a CLI observer's)
    # @param ledger [CompositionLedger, nil] When given, the journal is
    #   replayed and folded into it at plan_completed (ADR-025 point 4). A
    #   fold that fails is logged, never raised: the run already happened.
    # @param more_hooks [Hash] Hooks given as keywords (the pre-0.5 call
    #   style, `lifecycle_hooks(after_task_success: ...)`), merged into hooks
    # @return [Hash] Hooks that journal each event, then delegate
    def lifecycle_hooks(hooks = {}, ledger: nil, **more_hooks)
      hooks = hooks.merge(more_hooks)
      {
        after_agent_build: chain(hooks[:after_agent_build]) do |task_id:, task:, agent:, build_duration:|
          choice = agent.assembly if agent.is_a?(Agent)
          @mutex.synchronize { @agents[task_id] = agent } if agent.is_a?(Agent)
          record(:agent_built, task_id: task_id, description: task.description, **choice.to_journal) if choice
        end,
        before_task_execution: chain(hooks[:before_task_execution]) do |task_id:, task:|
          refuse_records_in_workspace!(task, ledger)
          record(:task_started, task_id: task_id, description: task.description)
        end,
        after_task_success: chain(hooks[:after_task_success]) do |task_id:, task:, result:, duration:|
          record(:task_succeeded, task_id: task_id, description: task.description, duration: duration, output: result.output,
            **outcome_fields(result.stats), **token_fields(result), **model_fields(result), **cost_fields(result.stats&.cost),
            **attempt_fields(task_id))
        end,
        after_task_failure: chain(hooks[:after_task_failure]) do |task_id:, task:, failure:, duration:|
          record(:task_failed, task_id: task_id, description: task.description, duration: duration,
            completed: false, error: failure.message, error_type: failure.type,
            **(Outcome.truncated?(nil, nil, failure.type) ? {truncated: true} : {}),
            retryable: failure.respond_to?(:retryable?) ? failure.retryable? : nil, **environment_fields(failure),
            **pause_token_fields(failure), **failure_model_fields(failure), **cost_fields(failure.respond_to?(:cost) ? failure.cost : nil),
            **attempt_fields(task_id))
        end,
        task_awaiting_human: chain(hooks[:task_awaiting_human]) do |task_id:, task:, failure:|
          record(:task_awaiting_human, task_id: task_id, description: task.description,
            error_type: failure.type, message: failure.message, **tool_pause_fields(failure))
        end,
        task_human_answered: chain(hooks[:task_human_answered]) do |task_id:, task:, answer:, recorded_task_id:|
          record(:task_human_answered, task_id: task_id, recorded_task_id: recorded_task_id,
            description: task.description, answer: answer)
        end,
        task_declined: chain(hooks[:task_declined]) do |task_id:, task:, failure:, duration:|
          record(:task_declined, task_id: task_id, description: task.description, duration: duration,
            completed: false, declined: true, error: failure.message, error_type: failure.type)
        end,
        plan_completed: chain(hooks[:plan_completed]) do |plan_id:, status:, execution_time:, tasks:, results:|
          record(:plan_completed, plan_id: plan_id, status: status, execution_time: execution_time)
          fold_into(ledger) if ledger
        end
      }
    end

    # Appends an event to the journal - locked, flushed, and fsynced.
    # Every line gets a stable id (a UUID unless the payload names one), so
    # a line written twice is read once (ADR-027 point 9). A payload's id:
    # is the line's identity: give one only to a line that is the same
    # event if written again (the trial runner names each trial's outcome
    # line by its trial id). Replay reports a different line under an id
    # already used as damage.
    #
    # @note Concurrency contract: thread-safe (a Mutex serializes
    #   writers in-process) AND cross-process safe (flock serializes
    #   writers across processes). Pinned by the concurrency contract
    #   spec and the threads/process drills.
    # @param event [Symbol, String] The event name
    # @param payload [Hash] Event data (must be JSON-serializable)
    # @return [void]
    def record(event, payload = {})
      at = Time.now.utc.iso8601(3)
      payload = {id: SecureRandom.uuid}.merge(payload)
      line = begin
        JSON.generate({event: event, at: at}.merge(payload), max_nesting: 0)
      rescue JSON::GeneratorError => e
        # A journal write is a side effect of a task that already
        # finished; it must never be the thing that fails it. Bytes JSON
        # can't carry are replaced, so every field (the outcome, its error
        # type, the cost) is still there, and the line says so.
        note = {"payload_error" => e.class.name, "payload_inspect" => payload.inspect.scrub("?")[0, 500]}
        JSON.generate({"event" => event, "at" => at}.merge(encodable(payload), note), max_nesting: 0)
      end

      @mutex.synchronize do
        File.open(@path, "a") do |file|
          file.flock(File::LOCK_EX)
          file.puts(line)
          file.flush
          file.fsync if ((@writes += 1) % @fsync_every).zero?
        end
      end
    end

    # Forces durability of everything written so far - call before
    # relying on a group-committed journal (e.g. at plan completion)
    # @return [void]
    def sync
      @mutex.synchronize do
        File.open(@path, "a") { |file| file.fsync } if File.exist?(@path)
      end
    end

    # Claims a journal for a single resumer: a non-blocking exclusive
    # flock on the sidecar <path>.lock. Hold the returned File for the
    # life of the run and close it when done. A crashed holder's lock is
    # released by the OS when its descriptor closes - no lease, no clock.
    #
    # @param path [String] The journal being resumed
    # @return [File] The open lock file; closing it releases the claim
    # @raise [Errors::JournalBusyError] If another process holds the claim
    def self.claim(path)
      path = File.expand_path(path)
      FileUtils.mkdir_p(File.dirname(path))
      lock = File.open("#{path}.lock", File::RDWR | File::CREAT, 0o644)
      return lock if lock.flock(File::LOCK_EX | File::LOCK_NB)

      lock.close
      raise Errors::JournalBusyError.new(path)
    end

    # Replays a journal file into resumable state.
    #
    # The default mode is :tolerant, because the file being replayed
    # is - by this class's reason for existing - a file that may end
    # mid-write: every whole line is salvaged, and torn, mis-encoded,
    # or shape-broken lines are recorded on state.damage instead of
    # raising. Recovery tools must never be the second thing that
    # fails. Audit tools that WANT to fail on damage pass
    # mode: :strict and get a JournalDamagedError naming the line.
    #
    # A line that repeats one already read (same id, same content) is
    # dropped before anything is summed. A different line under an id
    # already read is damage: reported, and kept under an id of its own
    # ("<id>@<line>"). Lines from before ids existed are identified by
    # their content, so a byte-identical repeat is dropped too.
    #
    # @param path [String] The journal file to replay
    # @param mode [Symbol] :tolerant (salvage + report) or :strict (raise)
    # @return [ReplayedState] What completed, what failed, and what it produced
    # @raise [Errors::JournalDamagedError] In :strict mode, on the first damaged line
    def self.replay(path:, mode: :tolerant)
      state = ReplayedState.new(
        plan_id: nil,
        status: nil,
        completed_task_ids: [],
        failed_task_ids: [],
        outputs: {},
        failures: {},
        events: [],
        descriptions: {},
        durations: {},
        duration_samples: Hash.new { |h, k| h[k] = [] },
        damage: [],
        tokens: {},
        awaiting_human: {},
        human_answers: {},
        declined: {},
        path: File.expand_path(path),
        models: {},
        attempts: [],
        plans: {},
        costs: {}
      )
      open_task_ids = []
      open_attempts = []
      builds = {}
      seen = {}

      return state unless File.exist?(path)

      line_number = 0
      File.foreach(path) do |line|
        line_number += 1
        entry = begin
          stripped = line.scrub("�").strip
          next if stripped.empty?

          parsed = JSON.parse(stripped, symbolize_names: true, max_nesting: 0)
          parsed[:id] ||= "line-#{Digest::SHA256.hexdigest(stripped)[0, 16]}" if parsed.is_a?(Hash)
          parsed
        rescue JSON::ParserError, EncodingError => e
          if mode == :strict
            raise Errors::JournalDamagedError.new("unparseable journal line: #{e.message[0, 60]}", line_number: line_number)
          end
          state.damage << {line: line_number, reason: e.class.name}
          next
        end

        if TASK_EVENTS.include?(entry[:event]) && !entry[:task_id].is_a?(String)
          if mode == :strict
            raise Errors::JournalDamagedError.new("#{entry[:event]} line missing a String task_id", line_number: line_number)
          end
          state.damage << {line: line_number, reason: "missing task_id"}
          next
        end

        unless entry.is_a?(Hash)
          raise Errors::JournalDamagedError.new("journal line is not an object", line_number: line_number) if mode == :strict

          state.damage << {line: line_number, reason: "not an object"}
          next
        end
        if (first = seen[entry[:id]])
          # A repeat of the same line is read once (ADR-027 point 9). A
          # different line under an id already read is damage, never
          # silently dropped: it is kept under an id of its own.
          next if first[:entry] == entry

          if mode == :strict
            raise Errors::JournalDamagedError.new("line reuses the id of line #{first[:line]}", line_number: line_number)
          end
          state.damage << {line: line_number, reason: "id #{entry[:id]} already used by line #{first[:line]}"}
          entry[:id] = "#{entry[:id]}@#{line_number}"
        end

        seen[entry[:id]] = {entry: entry, line: line_number}
        state.events << entry
        if entry[:task_id] && entry[:description]
          state.descriptions[entry[:task_id]] = entry[:description]
        end
        open_task_ids << entry[:task_id] if TASK_EVENTS.include?(entry[:event]) && !open_task_ids.include?(entry[:task_id])

        # Every priced attempt was billed, a failed one before a retry too.
        # A tool-level pause is priced on its task_failed line, and a resumed
        # turn prices only its own requests, so the two never overlap.
        if %w[task_succeeded task_failed].include?(entry[:event]) && entry[:cost].is_a?(Numeric)
          state.costs[entry[:task_id]] = state.costs.fetch(entry[:task_id], 0) + entry[:cost]
        end

        if OUTCOME_EVENTS.include?(entry[:event])
          number = open_attempts.count { |a| a[:task_id] == entry[:task_id] } +
            state.attempts.count { |a| a.task_id == entry[:task_id] } + 1
          # An attempt runs under the agent_built line before it, once: a
          # retry whose build failed has none, and is charged to nothing
          open_attempts << {id: entry[:id], task_id: entry[:task_id], number: number, build: builds.delete(entry[:task_id]), outcome: entry}
        end

        case entry[:event]
        when "agent_built"
          builds[entry[:task_id]] = entry
        when "task_succeeded"
          task_id = entry[:task_id]
          state.tokens[task_id] = entry.slice(:prompt_tokens, :completion_tokens, :total_tokens) if entry.key?(:total_tokens)
          state.models[task_id] = entry[:model] if entry[:model]
          if Outcome.truncated?(entry[:finish_reason], entry[:truncated])
            # Half an answer is not a completed task: --resume runs it again
            unless state.completed_task_ids.include?(task_id)
              state.failed_task_ids << task_id unless state.failed_task_ids.include?(task_id)
              state.failures[task_id] = {message: "the reply was cut off by the output limit", type: "truncated", retryable: nil}
            end
            next
          end
          state.completed_task_ids << task_id unless state.completed_task_ids.include?(task_id)
          state.failed_task_ids.delete(task_id)
          state.failures.delete(task_id)
          state.awaiting_human.delete(task_id)
          state.outputs[task_id] = entry[:output]
          if entry[:description] && entry[:duration]
            state.durations[entry[:description]] = entry[:duration]
            state.duration_samples[entry[:description]] << entry[:duration]
          end
        when "task_failed"
          task_id = entry[:task_id]
          unless state.completed_task_ids.include?(task_id)
            state.failed_task_ids << task_id unless state.failed_task_ids.include?(task_id)
            state.failures[task_id] = {message: entry[:error], type: entry[:error_type], retryable: entry[:retryable]}
            state.models[task_id] = entry[:model] if entry[:model]
          end
        when "task_awaiting_human"
          task_id = entry[:task_id]
          unless state.completed_task_ids.include?(task_id)
            state.awaiting_human[task_id] = {
              question: entry[:question] || entry[:message],
              error_type: entry[:error_type],
              message: entry[:message],
              at: entry[:at]
            }
            if entry[:questions]
              state.awaiting_human[task_id][:questions] = entry[:questions]
              state.awaiting_human[task_id][:chat_state] = entry[:chat_state]
            end
            # A fresh pause reopens the question: an answer from an
            # earlier round no longer counts as the claim for this one.
            state.human_answers.delete(task_id)
          end
        when "task_human_answered"
          # Ids are per-run: the answer closes the question under the id
          # the pause was recorded with, not the re-run's fresh id.
          task_id = entry[:recorded_task_id] || entry[:task_id]
          state.awaiting_human.delete(task_id)
          state.human_answers[task_id] = {answer: entry[:answer], answered_by: entry[:answered_by], at: entry[:at]}
        when "task_declined"
          task_id = entry[:task_id]
          unless state.completed_task_ids.include?(task_id)
            state.failed_task_ids.delete(task_id)
            state.failures.delete(task_id)
            state.awaiting_human.delete(task_id)
            state.declined[task_id] = {message: entry[:error], type: entry[:error_type], at: entry[:at]}
          end
        when "plan_completed"
          state.plan_id = entry[:plan_id]
          state.status = entry[:status]&.to_sym
          if entry[:plan_id]
            state.plans[entry[:plan_id]] = (state.plans[entry[:plan_id]] || []) | open_task_ids
            open_task_ids = []
            state.attempts.concat(open_attempts.map { |a| Attempt.new(**a, plan_id: entry[:plan_id]) })
            open_attempts = []
          end
        end
      end

      state.attempts.concat(open_attempts.map { |a| Attempt.new(**a, plan_id: nil) })
      state
    end

    # Replays this journal and folds it into a ledger. A fold whose trials
    # nothing judged is logged as a warning: on the default path no verdict
    # source exists, and scores can't rise without one.
    # @param ledger [CompositionLedger]
    # @return [Array<String>] trial ids folded; empty when the fold failed
    def fold_into(ledger)
      sync
      trials = ledger.fold(self.class.replay(path: @path))
      if !trials.empty? && ledger.respond_to?(:unjudged?) && ledger.unjudged?(trials)
        Agentic.logger.warn("Ledger: #{trials.size} trial(s) from #{@path} have no verdict source: they are unjudged " \
          "(or errored) and move no score. Fold with an evaluation, or run trials with --fold, for scores to rise.")
      end
      trials
    rescue => e
      Agentic.logger.warn("Could not fold #{@path} into the ledger: #{e.message}")
      []
    end

    private

    # A payload JSON can carry: String keys (a Symbol and a String spelling
    # of one key become one, the last), invalid bytes replaced, and a number
    # or object it has no form for written as text
    def encodable(value)
      case value
      when Hash then value.to_h { |k, v| [encodable(k.to_s), encodable(v)] }
      when Array then value.map { |v| encodable(v) }
      when String then value.dup.force_encoding(Encoding::UTF_8).scrub("?")
      when Float then value.finite? ? value : value.to_s
      when Integer, Symbol, true, false, nil then value
      else encodable(value.to_s)
      end
    end

    # The library path's form of the CLI's check (#175): an agent that can
    # write to the journal or the ledger could forge its own record
    # @raise [Errors::RecordInWorkspaceError]
    def refuse_records_in_workspace!(task, ledger)
      workspace = task.workspace if task.respond_to?(:workspace)
      return unless workspace.respond_to?(:path)

      OutsideRecords.check!(workspace.path, "journal" => @path, "ledger" => (ledger.path if ledger.respond_to?(:path)),
        "agent store" => Agentic.configuration.agent_store_path)
    end

    # What a task_succeeded line says about the answer (ADR-027 point 1): a
    # reply cut off by the output limit is not a completed answer. Whether
    # it passed is for a verdict source to say, so no line written here
    # claims it.
    # @param stats [GenerationStats, nil]
    # @return [Hash] completed:, truncated:, and finish_reason: when known
    def outcome_fields(stats)
      reason = stats.respond_to?(:finish_reason) ? stats.finish_reason : nil
      truncated = Outcome.truncated?(reason)
      {completed: !truncated, truncated: truncated, finish_reason: reason}.compact
    end

    # Every HTTP attempt the task's LLM client made for its last call, with
    # its outcome and any cost (ADR-027 point 6): absent when unknown
    # @param task_id [String]
    # @return [Hash] llm_attempts:, or empty
    def attempt_fields(task_id)
      agent = @mutex.synchronize { @agents.delete(task_id) }
      client = agent&.llm_client
      attempts = client.respond_to?(:last_attempts) ? client.last_attempts : nil
      (attempts.is_a?(Array) && !attempts.empty?) ? {llm_attempts: attempts} : {}
    end

    # Token usage fields for a task_succeeded line. Absent (not zero) when
    # the result carries no stats or the provider reported no usage, so a
    # replay can tell "unknown" from "free".
    # @param result [TaskResult] The task's result
    # @return [Hash] prompt/completion/total token counts, or empty
    def token_fields(result)
      stats = result.respond_to?(:stats) ? result.stats : nil
      return {} unless stats&.usage_reported?

      {prompt_tokens: stats.prompt_tokens, completion_tokens: stats.completion_tokens, total_tokens: stats.total_tokens}
    end

    # The model that answered, for a task_succeeded line. Absent when the
    # result carries no stats or the provider didn't name the model, so a
    # replay can tell "unknown" from any particular model.
    # @param result [TaskResult] The task's result
    # @return [Hash] model:, or empty
    def model_fields(result)
      model = result.stats&.model
      model ? {model: model} : {}
    end

    # Where a failure came from, when that wasn't the composition
    # ({EnvironmentalCause}). Absent otherwise.
    # @param failure [TaskFailure]
    # @return [Hash] environment:, or empty
    def environment_fields(failure)
      environment = failure.environment if failure.respond_to?(:environment)
      environment ? {environment: environment} : {}
    end

    # The model a failed attempt ran on, for a task_failed line. Absent when
    # unknown (or for failures from before 0.5).
    # @param failure [TaskFailure]
    # @return [Hash] model:, or empty
    def failure_model_fields(failure)
      model = failure.model if failure.respond_to?(:model)
      model ? {model: model} : {}
    end

    # Tokens a turn used before it paused for a person, for its task_failed
    # line. They go there and not on task_awaiting_human, which follows it
    # for the same attempt, so each attempt's spend is on one line.
    # @param failure [TaskFailure]
    # @return [Hash] prompt/completion/total token counts, or empty
    def pause_token_fields(failure)
      pause = failure.respond_to?(:pause) ? failure.pause : nil
      pause&.dig(:usage) || {}
    end

    # USD for a task line. Absent when RubyLLM couldn't price the model, so
    # a replay can tell "unknown" from "free" (C18).
    # @param cost [Float, nil]
    # @return [Hash] cost:, or empty
    def cost_fields(cost)
      cost.is_a?(Numeric) ? {cost: cost} : {}
    end

    # The questions and chat state of a tool-level pause (ADR-023 point 7),
    # or nothing for a task-level one, so old pause events keep their shape.
    # Replay parses with symbolize_names, so both come back symbol-keyed;
    # JournalToolCallState.from_h accepts either.
    # @param failure [TaskFailure] The failure that paused the task
    # @return [Hash] questions:/chat_state:, or empty
    def tool_pause_fields(failure)
      pause = failure.respond_to?(:pause) ? failure.pause : nil
      return {} unless pause

      {questions: pause[:questions], chat_state: pause[:chat_state]}
    end

    # Wraps a journaling block so an existing hook still runs afterwards
    def chain(existing, &journal_block)
      return journal_block unless existing

      ->(**kwargs) {
        journal_block.call(**kwargs)
        existing.call(**kwargs)
      }
    end
  end
end
