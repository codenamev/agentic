# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

module Agentic
  # A dated judgement on a planned comparison, kept apart from ledger
  # totals (ADR-027 point 4). Promotion needs a verdict, never a tally of
  # runs (see {CompositionLedger::Standing#promoted_id}).
  #
  # * An invalid verdict is inconclusive, never a rejection: truncation, a
  #   ceiling or floor, or a plan written after the first trial makes the
  #   comparison meaningless. What the test alone said is kept in
  #   statistics["test_outcome"].
  # * An expired verdict is unknown, not failed.
  #
  # The judge that produced it is an outside item (ADR-027): verdicts are
  # written by the trial runner from its separate judge process, never by
  # agentic's runtime.
  #
  # @!attribute [r] id
  #   @return [String]
  # @!attribute [r] plan
  #   @return [Hash] the {AnalysisPlan#reference} it was decided under
  # @!attribute [r] judge
  #   @return [Hash] the judge's identity and version
  # @!attribute [r] model
  #   @return [Hash] the full model identity (requested, reported, provider, host, API, settings)
  # @!attribute [r] trials
  #   @return [Array<String>] ids of the trials it rests on
  # @!attribute [r] outcome
  #   @return [String] promote, reject or inconclusive
  # @!attribute [r] valid
  #   @return [Boolean]
  # @!attribute [r] invalid_reasons
  #   @return [Array<String>]
  # @!attribute [r] validity
  #   @return [Hash] "expires_at" (required by the ledger) and "scope". A
  #     verdict holds until it expires; it has no use count
  # @!attribute [r] current
  #   @return [String, nil] the current composition's id
  # @!attribute [r] candidate
  #   @return [String, nil] the candidate composition's id
  # @!attribute [r] signature
  #   @return [String, nil] the slot, as a label
  # @!attribute [r] decided_at
  #   @return [String] ISO 8601
  # @!attribute [r] statistics
  #   @return [Hash] the test's figures
  Verdict = Data.define(:id, :plan, :judge, :model, :trials, :outcome, :valid, :invalid_reasons, :validity,
    :current, :candidate, :signature, :decided_at, :statistics) do
    # @param hash [Hash] {#to_h} output, String or Symbol keys
    # @return [Verdict]
    def self.from_h(hash)
      hash = hash.to_h.transform_keys(&:to_sym)
      new(**members.to_h { |m| [m, hash[m]] }.compact)
    end

    # @param plan [Hash] the plan's reference ("sha256", "created_at")
    # @param outcome [String] what the decision rule said
    # @param valid [Boolean]
    # @param invalid_reasons [Array<String>]
    # @param trials [Array<String>]
    # @param id [String, nil]
    # @param judge [Hash]
    # @param model [Hash]
    # @param validity [Hash]
    # @param current [String, nil]
    # @param candidate [String, nil]
    # @param signature [String, nil]
    # @param decided_at [String, nil]
    # @param statistics [Hash]
    # @raise [ArgumentError] for an outcome other than promote, reject or inconclusive
    def initialize(plan:, outcome:, trials:, id: nil, judge: {}, model: {}, valid: true, invalid_reasons: [], validity: {},
      current: nil, candidate: nil, signature: nil, decided_at: nil, statistics: {})
      outcomes = self.class::OUTCOMES
      raise ArgumentError, "outcome must be one of #{outcomes.join(", ")}, got #{outcome.inspect}" unless outcomes.include?(outcome.to_s)

      plain = ->(h) { JSON.parse(JSON.generate(h.to_h)) }
      statistics = plain.call(statistics)
      reasons = Array(invalid_reasons).map(&:to_s)
      valid = valid == true && reasons.empty?
      statistics["test_outcome"] ||= outcome.to_s unless valid
      outcome = self.class.decided_outcome(outcome, valid)
      super(id: id || "v-#{SecureRandom.uuid}", plan: plain.call(plan), judge: plain.call(judge), model: plain.call(model),
            trials: Array(trials).map(&:to_s), outcome: outcome.to_s, valid: valid, invalid_reasons: reasons,
            validity: plain.call(validity), current: current, candidate: candidate, signature: signature,
            decided_at: decided_at || Time.now.utc.iso8601(3), statistics: statistics)
    end

    # The same verdict with more reasons it is invalid
    # @param reasons [Array<String>]
    # @return [Verdict]
    def invalidate(*reasons)
      return self if reasons.empty?

      self.class.new(**to_h.transform_keys(&:to_sym), valid: false, invalid_reasons: invalid_reasons + reasons,
        outcome: statistics["test_outcome"] || outcome)
    end

    # @param now [Time]
    # @return [Boolean] whether its validity has run out
    def expired?(now = Time.now)
      expires = validity["expires_at"]
      !expires.nil? && Time.iso8601(expires) <= now
    end

    # @param now [Time]
    # @return [String] "unknown" once expired, else the outcome
    def status(now = Time.now)
      expired?(now) ? "unknown" : outcome
    end

    # @param now [Time]
    # @return [Boolean] a valid, unexpired promote
    def promotes?(now = Time.now)
      status(now) == "promote"
    end

    # @return [Hash{String=>Object}]
    def to_h
      self.class.members.to_h { |m| [m.to_s, public_send(m)] }
    end
  end

  # What a verdict can say
  Verdict::OUTCOMES = %w[promote reject inconclusive].freeze

  # The one rule for an invalid comparison (ADR-027 point 4, #171): it is
  # inconclusive, never a rejection or a promotion. The trial runner's
  # summary and every Verdict use it.
  # @param test_outcome [String] what the decision rule said
  # @param valid [Boolean]
  # @return [String] test_outcome when valid, else "inconclusive"
  def Verdict.decided_outcome(test_outcome, valid)
    valid ? test_outcome.to_s : "inconclusive"
  end
end
