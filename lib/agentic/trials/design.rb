# frozen_string_literal: true

module Agentic
  module Trials
    # Turns a matrix into conditions and a run schedule.
    #
    # * full: every combination of levels.
    # * fractional: a regular 2^(k-p) fraction of two-level factors. Factors
    #   named in design.generators are set by the product (in -1/+1 coding)
    #   of their generator factors; without generators, the last factor is
    #   the product of all others (a half fraction of resolution k).
    # * leave_one_out: every factor at its last level, plus one condition
    #   per factor with that factor at its first level.
    # * verdict: the two levels of the one factor, current then candidate.
    #
    # design.dominant names a factor; its "only this part" condition (that
    # factor at its last level, every other at its first) is added when
    # the design lacks it.
    #
    # Every condition runs every task the same number of times (balanced),
    # in an order shuffled by the seed. A verdict interleaves: each task's
    # repetition runs both versions back to back, in a random order.
    module Design
      # One cell of the design
      # @!attribute [r] id
      #   @return [String] e.g. "c03"
      # @!attribute [r] levels
      #   @return [Hash{String=>String}] factor name => level name
      Condition = Data.define(:id, :levels) do
        # @return [String] e.g. "placement=tool, terse=on"
        def label
          levels.map { |factor, level| "#{factor}=#{level}" }.join(", ")
        end

        # @return [Hash]
        def to_h
          {"id" => id, "levels" => levels}
        end
      end

      # One scheduled run
      # @!attribute [r] index
      #   @return [Integer] position in the schedule
      # @!attribute [r] condition
      #   @return [Condition]
      # @!attribute [r] task
      #   @return [Suite::Task]
      # @!attribute [r] repetition
      #   @return [Integer] 1-based
      Run = Data.define(:index, :condition, :task, :repetition)

      module_function

      # @param matrix [Matrix]
      # @return [Array<Condition>]
      # @raise [Errors::TrialRefusedError] when the design can't be built
      def conditions(matrix)
        combos = case matrix.design_type
        when "fractional" then fractional(matrix)
        when "leave_one_out" then leave_one_out(matrix)
        else full(matrix)
        end
        combos = add_dominant(matrix, combos)
        combos.each_with_index.map { |levels, i| Condition.new(id: format("c%02d", i + 1), levels: levels) }
      end

      # @param conditions [Array<Condition>]
      # @param tasks [Array<Suite::Task>]
      # @param repetitions [Integer]
      # @param seed [Integer]
      # @param interleave [Boolean] pair the conditions per task and repetition (verdicts)
      # @return [Array<Run>] the whole schedule, in run order
      def schedule(conditions, tasks, repetitions:, seed:, interleave: false)
        random = Random.new(seed)
        cells = tasks.product((1..repetitions).to_a)
        ordered = if interleave
          cells.shuffle(random: random).flat_map do |task, rep|
            conditions.shuffle(random: random).map { |condition| [condition, task, rep] }
          end
        else
          conditions.product(cells).map { |condition, (task, rep)| [condition, task, rep] }.shuffle(random: random)
        end
        ordered.each_with_index.map { |(condition, task, rep), i| Run.new(index: i, condition: condition, task: task, repetition: rep) }
      end

      # The defining relation's shortest word: 3 means main effects are
      # aliased with pairwise interactions, 5 or more keeps pairs clear.
      # @param matrix [Matrix]
      # @return [Integer, nil] nil for designs that aren't regular fractions
      def resolution(matrix)
        return nil unless matrix.design_type == "fractional"

        words = generators(matrix).map { |factor, base| ([factor] + base).sort }
        group = words.each_with_index.flat_map { |_, i| words.combination(i + 1).to_a }.map do |combo|
          combo.reduce([]) { |acc, word| (acc - word) | (word - acc) }
        end
        group.reject(&:empty?).map(&:size).min
      end

      # @param matrix [Matrix]
      # @return [Hash{String=>Array<String>}] generated factor => the factors it multiplies
      def generators(matrix)
        declared = matrix.design["generators"]
        return declared.transform_values { |v| Array(v).map(&:to_s) } if declared.is_a?(Hash) && !declared.empty?

        names = matrix.factors.map(&:name)
        {names.last => names[0...-1]}
      end

      # -- designs --

      def full(matrix)
        matrix.factors.map { |f| f.level_names.map { |level| [f.name, level] } }
          .reduce([[]]) { |acc, options| acc.product(options).map { |prefix, pair| prefix + [pair] } }
          .map(&:to_h)
      end

      def fractional(matrix)
        not_two = matrix.factors.reject { |f| f.levels.size == 2 }.map(&:name)
        raise Errors::TrialRefusedError, "a fractional design needs two-level factors (#{not_two.join(", ")} aren't)" unless not_two.empty?

        gens = generators(matrix)
        unknown = (gens.keys + gens.values.flatten).uniq - matrix.factors.map(&:name)
        raise Errors::TrialRefusedError, "design.generators name unknown factors: #{unknown.join(", ")}" unless unknown.empty?

        base = matrix.factors.map(&:name) - gens.keys
        raise Errors::TrialRefusedError, "generators may only use base factors" unless (gens.values.flatten - base).empty?

        [-1, 1].repeated_permutation(base.size).map do |signs|
          coded = base.zip(signs).to_h
          gens.each { |factor, from| coded[factor] = from.map { |name| coded[name] }.reduce(1, :*) }
          matrix.factors.to_h { |f| [f.name, f.level_names[(coded[f.name] == 1) ? 1 : 0]] }
        end
      end

      def leave_one_out(matrix)
        all_on = matrix.factors.to_h { |f| [f.name, f.level_names.last] }
        [all_on] + matrix.factors.map { |f| all_on.merge(f.name => f.level_names.first) }
      end

      def add_dominant(matrix, combos)
        dominant = matrix.design["dominant"]
        return combos unless dominant

        factor = matrix.factor(dominant.to_s)
        only = matrix.factors.to_h { |f| [f.name, f.level_names.first] }.merge(factor.name => factor.level_names.last)
        combos.include?(only) ? combos : combos + [only]
      rescue KeyError
        raise Errors::TrialRefusedError, "design.dominant names no factor: #{dominant}"
      end
    end
  end
end
