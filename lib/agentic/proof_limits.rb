# frozen_string_literal: true

require "time"

module Agentic
  # The loosest analysis plan a counted verdict may rest on (ADR-027's
  # threat model: Phase 1 catches a careless plan). A plan states its own
  # rules of proof; these limits, set in configuration, say which rules
  # prove anything. {CompositionLedger#record_verdict} records a verdict
  # invalid when its plan breaks one, so a hand-written plan can't get
  # around them, and the trial runner says so before it spends anything.
  #
  # An outside item (ADR-027, the rules of proof): a person sets them
  # (LegacyConfiguration#proof_limits), and nothing in agentic's runtime does.
  #
  # @example Ask for more tasks than the default
  #   Agentic.configure { |c| c.proof_limits = {min_tasks: 71} }
  #
  # @!attribute [r] max_alpha
  #   @return [Numeric] the largest two-sided significance level (0.05)
  # @!attribute [r] min_gain
  #   @return [Numeric] the smallest minimum gain a plan may declare (0.05)
  # @!attribute [r] min_tasks
  #   @return [Integer] the fewest tasks both versions ran (30)
  # @!attribute [r] max_errors
  #   @return [Numeric] the largest share of errored trials a plan may allow (0.05)
  # @!attribute [r] max_truncation
  #   @return [Numeric] the largest share of truncated trials a plan may allow (0)
  # @!attribute [r] max_validity_days
  #   @return [Numeric] the longest a verdict may hold (180)
  # @!attribute [r] allow_underpowered
  #   @return [Boolean] whether a design too small for its declared effect
  #     may give a verdict (false)
  # @!attribute [r] rules
  #   @return [Array<String>] the decision rules a counted verdict may use
  #     (Trials::Statistics::RULES). Only "default" unless a person adds
  #     "significant", which accepts a gain of any size that isn't chance
  ProofLimits = Data.define(:max_alpha, :min_gain, :min_tasks, :max_errors, :max_truncation, :max_validity_days, :allow_underpowered, :rules) do
    def initialize(max_alpha: 0.05, min_gain: 0.05, min_tasks: 30, max_errors: 0.05, max_truncation: 0.0, max_validity_days: 180,
      allow_underpowered: false, rules: %w[default])
      super
      numbers = to_h.except(:allow_underpowered, :rules)
      bad = numbers.reject { |_, value| value.is_a?(Numeric) && value >= 0 }
      raise ArgumentError, "proof limits must be numbers, 0 or more: #{bad.map { |k, v| "#{k} #{v.inspect}" }.join(", ")}" unless bad.empty?
    end

    # @param plan [Hash] {AnalysisPlan#to_h}
    # @return [Array<String>] every limit the plan breaks; a value it
    #   doesn't state breaks its limit
    def problems(plan)
      rule = plan["decision_rule"].to_h
      sample = plan["sample_size"].to_h
      found = [
        over("alpha", rule["alpha"], max_alpha),
        under("min_gain", rule["min_gain"], min_gain),
        under("tasks", sample["tasks"], min_tasks),
        over("max_errors", rule["max_errors"], max_errors),
        over("max_truncation", rule["max_truncation"], max_truncation)
      ]
      name = rule["rule"] || "default"
      found << "its plan's rule (#{name}) isn't one of #{rules.join(", ")}" unless rules.include?(name)
      found << "its plan's alpha must be above 0" if rule["alpha"].is_a?(Numeric) && !rule["alpha"].positive?
      found << underpowered(sample) unless allow_underpowered || sample["underpowered"] == false
      found.compact
    end

    # @param expires_at [Time]
    # @param now [Time]
    # @return [Array<String>] the limit an expiry breaks, if any
    def validity_problems(expires_at, now = Time.now)
      return [] if expires_at - now <= max_validity_days * 86_400

      ["it holds for longer than #{max_validity_days} days (proof_limits.max_validity_days)"]
    end

    private

    def underpowered(sample)
      figures = sample.values_at("tasks", "detectable", "effect_of_interest", "tasks_needed")
      return "its design is underpowered for the effect it declares, or doesn't say" unless figures.all?(Numeric)

      format("its design is underpowered: its %d tasks can detect %.1f points, and it declares %.1f; it needs about %d",
        figures[0], figures[1] * 100, figures[2] * 100, figures[3])
    end

    def over(name, value, limit)
      return "its plan states no #{name}" unless value.is_a?(Numeric)

      "its plan's #{name} (#{value}) is above the limit of #{limit}" if value > limit
    end

    def under(name, value, limit)
      return "its plan states no #{name}" unless value.is_a?(Numeric)

      "its plan's #{name} (#{value}) is below the limit of #{limit}" if value < limit
    end
  end
end
