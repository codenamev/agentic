# frozen_string_literal: true

module Agentic
  module Trials
    # A matrix of conditions (JSON or YAML): named factors, each with
    # ordered levels (the first is the reference), plus the design and the
    # decision rule, all declared before the run.
    #
    #   name: placement
    #   base:
    #     role: a careful assistant
    #     instructions: Answer the question.
    #     model: gpt-4o-mini
    #     provider: openai
    #     settings: {temperature: 0.0, max_tokens: 300}
    #   blocks:
    #     index: {version: "1", content: "...", description: "The docs index"}
    #   factors:
    #     - name: placement
    #       levels:
    #         - name: none
    #         - name: instructions
    #           blocks: [{block: index, mount: instructions}]
    #         - name: tool
    #           blocks: [{block: index, mount: tool}]
    #     - name: model
    #       levels:
    #         - {name: mini, model: {name: gpt-4o-mini, provider: openai}}
    #         - {name: haiku, model: {name: claude-haiku-4-5, provider: anthropic}}
    #   design: {type: full}          # full, fractional, leave_one_out or verdict
    #   effect_of_interest: 0.10      # or {main: 0.10, interaction: 0.15}
    #   baseline_pass_rate: 0.5
    #   decision: {min_gain: 0.10, alpha: 0.05, rule: default}   # or significant
    #   difference_sd: 0.39           # verdict mode: SD of per-task differences, from a pilot
    #   ceiling: 0.9                  # a pass rate above it (or below floor) blocks
    #   floor: 0.1                    #   the verdict's direction it makes impossible
    #   max_truncation: 0.0           # share of runs that may be cut off, per condition
    #   max_errors: 0.05              # share of runs that may end in an error, per condition
    #   shares: [{parts: [index, terse], reason: same source}]
    #   validity: {days: 90, scope: arithmetic tasks, these models}
    #
    # A level may set instructions (fragments: id, version, text), blocks
    # (a named content block and its mount point: instructions, input or
    # tool), model ({name, provider, settings}) and capabilities ({name,
    # version}).
    class Matrix
      # Where a content block can be placed
      MOUNTS = %w[instructions input tool].freeze

      # The designs the runner can generate
      DESIGNS = %w[full fractional leave_one_out verdict].freeze

      # One factor and its ordered levels
      # @!attribute [r] name
      #   @return [String]
      # @!attribute [r] levels
      #   @return [Array<Hash>] each level's spec; "name" is required
      Factor = Data.define(:name, :levels) do
        # @return [Array<String>] the level names, reference first
        def level_names
          levels.map { |level| level["name"] }
        end

        # @param name [String]
        # @return [Hash] that level's spec
        def level(name)
          levels.find { |level| level["name"] == name } || raise(KeyError, "#{self.name} has no level #{name}")
        end
      end

      # @return [String]
      attr_reader :name

      # @return [Hash] settings every condition starts from
      attr_reader :base

      # @return [Hash{String=>Hash}] named content blocks
      attr_reader :blocks

      # @return [Array<Factor>]
      attr_reader :factors

      # @return [Hash] "type" plus design options
      attr_reader :design

      # @return [Hash] the raw matrix, as declared
      attr_reader :data

      # @return [String] SHA-256 of the matrix's content
      attr_reader :sha256

      # @param path [String] a JSON or YAML matrix
      # @return [Matrix]
      # @raise [Errors::TrialRefusedError] when the matrix is invalid
      def self.load(path)
        new(Trials.load_file(path))
      end

      # @param data [Hash] the parsed matrix (String keys)
      # @raise [Errors::TrialRefusedError] when the matrix is invalid
      def initialize(data)
        @data = Trials.stringify(data)
        @name = @data["name"].to_s
        @base = @data["base"] || {}
        @blocks = @data["blocks"] || {}
        @factors = Array(@data["factors"]).map do |factor|
          Factor.new(name: factor["name"].to_s, levels: Array(factor["levels"]).map { |l| l.is_a?(Hash) ? l : {"name" => l.to_s} })
        end
        @design = {"type" => "full"}.merge(@data["design"] || {})
        @sha256 = Trials.digest(@data)
        validate!
      end

      # @return [String] full, fractional, leave_one_out or verdict
      def design_type
        @design["type"].to_s
      end

      # @return [Boolean] whether this is a two-version verdict
      def verdict?
        design_type == "verdict"
      end

      # The runtime slot the evidence is for (Composition.signature: the
      # task's role and requirement names, e.g. "writer:summarize+text_generation"),
      # when the capabilities alone don't give it: a task's requirements always
      # include text_generation, and leave out a capability's own dependencies
      # @return [String, nil]
      def slot
        @data["slot"]&.to_s
      end

      # @return [Hash{String=>Float}] "main" and, when declared, "interaction"
      def effect_of_interest
        value = @data["effect_of_interest"]
        value = {"main" => value} if value.is_a?(Numeric)
        value = {"main" => decision["min_gain"]} if value.nil? && decision["min_gain"]
        (value || {}).transform_values(&:to_f)
      end

      # @return [Float] the pass rate the power check assumes
      def baseline_pass_rate
        (@data["baseline_pass_rate"] || 0.5).to_f
      end

      # The decision rule, declared before the run: the minimum worthwhile
      # gain and the two-sided significance level
      # @return [Hash] "min_gain", "alpha", "rule" (Statistics#verdict)
      def decision
        {"alpha" => 0.05, "rule" => "default"}.merge(@data["decision"] || {})
      end

      # The no-pilot planning value of the SD of per-task differences
      # (#155): about 160 tasks for a 10-point verdict. A planning value,
      # not a verdict size: the suite, the model and the settings all
      # condition the real one, so a verdict is sized from a pilot on the
      # provider and kind of task in question (ADR-027 point 5).
      PLANNING_SD = 0.39

      # @return [Float] the SD of per-task differences assumed for verdict
      #   power: as declared (from a pilot), else {PLANNING_SD}
      def difference_sd
        (@data["difference_sd"] || PLANNING_SD).to_f
      end

      # @return [Boolean] whether difference_sd was declared rather than the planning value
      def difference_sd_declared?
        !@data["difference_sd"].nil?
      end

      # @return [Float] a pass rate above it is at the ceiling (#168); 0.9 unless declared
      def ceiling
        (@data["ceiling"] || 0.9).to_f
      end

      # @return [Float] a pass rate below it is at the floor (#168); 0.1 unless declared
      def floor
        (@data["floor"] || 0.1).to_f
      end

      # @return [Float] the share of a condition's runs that may be cut off by
      #   the output limit before its verdict is marked invalid (#166); 0 by
      #   default, since a truncated reply measures the limit, not the change
      def max_truncation
        (@data["max_truncation"] || 0.0).to_f
      end

      # Share of a condition's runs that may end in an error by default: one
      # transient error in a few hundred requests shouldn't void a paid
      # verdict (with 0, P(valid) over 200 requests is 37% at a 0.5% error rate)
      DEFAULT_MAX_ERRORS = 0.05

      # @return [Float] the share of a condition's runs that may end without
      #   an answer from the model, or without a score, before its verdict is
      #   marked invalid; {DEFAULT_MAX_ERRORS} unless declared. It is
      #   declared in the analysis plan. Such runs are left out of the
      #   pass rates, and the verdict cites them as missing
      def max_errors
        (@data["max_errors"] || DEFAULT_MAX_ERRORS).to_f
      end

      # @return [Array<Hash>] which parts share an information source or state
      def shares
        Array(@data["shares"])
      end

      # @return [Hash] where and for how long a result holds ("days", "scope")
      def validity
        {"days" => 90}.merge(@data["validity"] || {})
      end

      # @param name [String]
      # @return [Factor]
      def factor(name)
        @factors.find { |factor| factor.name == name } || raise(KeyError, "no factor #{name}")
      end

      private

      def validate!
        errors = []
        errors << "the matrix needs a name" if @name.empty?
        errors << "the matrix has no factors" if @factors.empty?
        errors << "design type must be one of #{DESIGNS.join(", ")}" unless DESIGNS.include?(design_type)
        @factors.each { |factor| errors.concat(factor_errors(factor)) }
        names = @factors.map(&:name)
        errors << "factor names repeat" if names.uniq.size != names.size
        if verdict? && !(@factors.size == 1 && @factors.first.levels.size == 2)
          errors << "a verdict compares two versions: one factor with two levels (current, then candidate)"
        end
        errors << "a verdict needs decision.min_gain declared before the run" if verdict? && decision["min_gain"].nil?
        errors << "validity.uses isn't enforced: a verdict holds until it expires (validity.days)" if validity.key?("uses")
        errors << "decision.rule must be one of #{Statistics::RULES.join(", ")}, got #{decision["rule"].inspect}" unless Statistics::RULES.include?(decision["rule"])
        errors.concat(range_errors)
        raise Errors::TrialRefusedError, errors unless errors.empty?
      end

      # Settings outside these ranges make every comparison meaningless.
      # What a counted verdict may rest on is stricter (ProofLimits)
      def range_errors
        checks = {
          "decision.alpha must be above 0 and below 1" => [decision["alpha"], ->(v) { v.positive? && v < 1 }],
          "decision.min_gain must be from 0 to 1" => [decision["min_gain"] || 0, ->(v) { v.between?(0, 1) }],
          "max_errors must be 0 or more and below 1" => [@data["max_errors"] || 0, ->(v) { v >= 0 && v < 1 }],
          "max_truncation must be 0 or more and below 1" => [@data["max_truncation"] || 0, ->(v) { v >= 0 && v < 1 }],
          "ceiling must be above 0.5, up to 1" => [@data["ceiling"] || 0.9, ->(v) { v > 0.5 && v <= 1 }],
          "floor must be 0 or more and below 0.5" => [@data["floor"] || 0.1, ->(v) { v >= 0 && v < 0.5 }],
          "effect_of_interest must be above 0, up to 1 (0.1 is 10 points)" => [effect("main"), ->(v) { v.positive? && v <= 1 }],
          "effect_of_interest.interaction must be above 0, up to 1" => [effect("interaction"), ->(v) { v.positive? && v <= 1 }],
          "difference_sd must be above 0, up to 1" => [@data["difference_sd"] || PLANNING_SD, ->(v) { v.positive? && v <= 1 }],
          "baseline_pass_rate must be above 0 and below 1" => [@data["baseline_pass_rate"] || 0.5, ->(v) { v.positive? && v < 1 }],
          "validity.days must be above 0" => [validity["days"], ->(v) { v.positive? }]
        }
        checks.filter_map { |message, (value, ok)| "#{message}, got #{value.inspect}" unless value.is_a?(Numeric) && ok.call(value) }
      end

      # A declared effect as written, or a value that passes when there is none
      def effect(name)
        declared = @data["effect_of_interest"]
        declared = {"main" => declared} unless declared.is_a?(Hash) || declared.nil?
        (declared || {}).fetch(name, 1)
      end

      def factor_errors(factor)
        errors = []
        errors << "factor #{factor.name} needs at least two levels" if factor.levels.size < 2
        names = factor.levels.map { |level| level["name"].to_s }
        errors << "factor #{factor.name} has a level without a name" if names.any?(&:empty?)
        errors << "factor #{factor.name} repeats a level name" if names.uniq.size != names.size
        factor.levels.each do |level|
          Array(level["blocks"]).each do |placement|
            block = placement["block"].to_s
            errors << "#{factor.name}=#{level["name"]} names unknown block #{block}" unless @blocks.key?(block)
            errors << "#{factor.name}=#{level["name"]} mounts #{block} at #{placement["mount"]} (use #{MOUNTS.join(", ")})" unless MOUNTS.include?(placement["mount"].to_s)
          end
        end
        errors
      end
    end
  end
end
