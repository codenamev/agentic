# frozen_string_literal: true

module Agentic
  module Trials
    # A task suite (JSON or YAML): the tasks a trial runs, how each is
    # judged, and what a run is expected to cost.
    #
    #   name: arithmetic
    #   version: "1"
    #   estimated_cost_per_run: 0.002   # USD; counts toward --budget when a run's cost is unknown
    #   judge: {version: "1", error_rate: 0.02, baseline: "frozen-2026-12"}
    #   scorer: score.rb                # optional default scorer for every task
    #   tasks:
    #     - id: add
    #       input: "What is 2 + 2? Reply with the number."
    #       assertions: [{type: contains, value: "4"}]
    #       held_out: false
    #       version: "1"
    #
    # Assertion types: contains, not_contains, equals, matches (a regular
    # expression). A scorer is a command run in a separate process (see
    # Judge). Neither ever reaches the candidate.
    class Suite
      # One task of a suite
      # @!attribute [r] id
      #   @return [String]
      # @!attribute [r] input
      #   @return [String] the prompt the candidate receives
      # @!attribute [r] assertions
      #   @return [Array<Hash>] built-in checks ("type", "value")
      # @!attribute [r] scorer
      #   @return [String, nil] absolute path of a scorer command
      # @!attribute [r] held_out
      #   @return [Boolean] whether the task is kept for confirmation
      # @!attribute [r] version
      #   @return [String]
      # @!attribute [r] source
      #   @return [String, nil] what the task was made from (a repository, a
      #     document, a template). Tasks that share one tend to pass and fail
      #     together, so the statistics treat a source as one observation
      Task = Data.define(:id, :input, :assertions, :scorer, :held_out, :version, :source) do
        def initialize(source: nil, **rest) = super
      end

      # Most tasks a suite may take from one source, unless its
      # max_tasks_per_source says otherwise
      MAX_TASKS_PER_SOURCE = 5

      # Assertion types the built-in judge knows
      ASSERTION_TYPES = %w[contains not_contains equals matches].freeze

      # @return [String]
      attr_reader :name

      # @return [String]
      attr_reader :version

      # @return [Array<Task>]
      attr_reader :tasks

      # @return [Float, nil] USD per run, counted when a run's cost is unknown
      attr_reader :estimated_cost_per_run

      # @return [Hash] the judge's declared identity ("version", "error_rate", ...)
      attr_reader :judge

      # @return [String] SHA-256 of the suite's content
      attr_reader :sha256

      # @param path [String] a JSON or YAML suite
      # @return [Suite]
      # @raise [Errors::TrialRefusedError] when the suite is invalid
      def self.load(path)
        new(Trials.load_file(path), base_dir: File.dirname(File.expand_path(path)))
      end

      # @param data [Hash] the parsed suite (String keys)
      # @param base_dir [String] where relative scorer paths resolve
      # @raise [Errors::TrialRefusedError] when the suite is invalid
      def initialize(data, base_dir: Dir.pwd)
        data = Trials.stringify(data)
        @name = data["name"].to_s
        @version = data["version"].to_s
        @estimated_cost_per_run = data["estimated_cost_per_run"]&.to_f
        @judge = data["judge"] || {}
        @sha256 = Trials.digest(data)
        default_scorer = data["scorer"]
        @max_tasks_per_source = data.fetch("max_tasks_per_source", MAX_TASKS_PER_SOURCE)
        @tasks = Array(data["tasks"]).map { |task| build_task(task, default_scorer, base_dir) }
        validate!
      end

      # @return [Array<Task>] tasks not held out
      def screen_tasks
        tasks.reject(&:held_out)
      end

      # @return [Array<Task>] tasks held out for confirmation
      def held_out_tasks
        tasks.select(&:held_out)
      end

      # @return [Array<String>] every scorer command the suite names
      def scorers
        tasks.filter_map(&:scorer).uniq
      end

      private

      def build_task(task, default_scorer, base_dir)
        task = {"input" => task} unless task.is_a?(Hash)
        scorer = task["scorer"] || default_scorer
        Task.new(
          id: task["id"].to_s,
          input: task["input"].to_s,
          assertions: Array(task["assertions"]),
          scorer: scorer && File.expand_path(scorer.to_s, base_dir),
          held_out: task["held_out"] == true,
          version: (task["version"] || "1").to_s,
          source: (task["source"].to_s.strip unless task["source"].to_s.strip.empty?)
        )
      end

      def validate!
        errors = []
        errors << "the suite needs a name" if @name.empty?
        errors << "the suite has no tasks" if @tasks.empty?
        ids = @tasks.map(&:id)
        errors << "every task needs an id" if ids.any?(&:empty?)
        errors << "task ids repeat: #{ids.tally.select { |_, n| n > 1 }.keys.join(", ")}" if ids.uniq.size != ids.size
        copies = @tasks.group_by { |task| task.input.to_s.strip }.values.select { |same| same.size > 1 }
        copies.each do |same|
          errors << "tasks #{same.map(&:id).join(", ")} have the same input: a copy is no more evidence (use --repetitions to run a task again)"
        end
        errors.concat(source_errors)
        @tasks.each do |task|
          errors << "task #{task.id} has neither assertions nor a scorer" if task.assertions.empty? && task.scorer.nil?
          bad = task.assertions.reject { |a| a.is_a?(Hash) && ASSERTION_TYPES.include?(a["type"].to_s) }
          errors << "task #{task.id} has unknown assertions (use #{ASSERTION_TYPES.join(", ")})" unless bad.empty?
          errors << "task #{task.id}'s scorer #{task.scorer} doesn't exist" if task.scorer && !File.file?(task.scorer)
        end
        raise Errors::TrialRefusedError, errors unless errors.empty?
      end

      def source_errors
        limit = @max_tasks_per_source
        return ["max_tasks_per_source must be a positive integer, got #{limit.inspect}"] unless limit.is_a?(Integer) && limit.positive?

        named, bare = @tasks.partition(&:source)
        return [] if named.empty?

        errors = bare.empty? ? [] : ["#{bare.map(&:id).join(", ")} name#{"s" if bare.size == 1} no source: name every task's, or none"]
        named.group_by(&:source).each do |source, tasks|
          errors << "source #{source} has #{tasks.size} tasks, more than #{limit} (max_tasks_per_source)" if tasks.size > limit
          errors << "source #{source} has held-out and other tasks: confirm on sources the screen never saw" if tasks.map(&:held_out).uniq.size > 1
        end
        errors
      end
    end
  end
end
