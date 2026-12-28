# frozen_string_literal: true

require "digest"
require "json"
require "time"

module Agentic
  # The analysis plan of a comparison, written and hashed before any
  # evidence exists (ADR-027 point 8): what is compared, the minimum gain
  # worth having, the decision rule, the sample size and the stopping rule.
  # A {Verdict} points to its plan by hash. The ledger stores the plan
  # itself ({CompositionLedger#record_plan}) before the trials run, and a
  # verdict is invalid if its plan isn't stored, doesn't match, or was
  # written after the first trial it rests on.
  #
  # The plan is one of the rules of proof, an outside item (ADR-027,
  # "outside the system's control"): the trial runner writes it from a
  # matrix a person declared, and nothing in agentic's runtime writes one.
  #
  # @!attribute [r] comparison
  #   @return [Hash] "current" and "candidate" (condition ids and labels)
  # @!attribute [r] min_gain
  #   @return [Float, nil] the smallest gain worth promoting
  # @!attribute [r] decision_rule
  #   @return [Hash] "rule", "alpha" and "test"
  # @!attribute [r] sample_size
  #   @return [Hash] "tasks", "repetitions" and "runs"
  # @!attribute [r] stopping_rule
  #   @return [String]
  # @!attribute [r] created_at
  #   @return [String] ISO 8601 time the plan was written
  AnalysisPlan = Data.define(:comparison, :min_gain, :decision_rule, :sample_size, :stopping_rule, :created_at) do
    # Reads a plan file, refusing one whose content doesn't match the hash
    # it was recorded under. A file's own "sha256" only shows the file is
    # self-consistent: anyone who edits the plan can rewrite it too, so
    # the expected hash has to come from outside the file (a verdict's
    # {#reference}, a manifest or the ledger's stored plan).
    # @param path [String]
    # @param expected_sha256 [String] the hash the plan was recorded under
    # @return [AnalysisPlan]
    # @raise [ArgumentError] when the content doesn't match expected_sha256
    #   (or the file's own hash)
    def self.read(path, expected_sha256:)
      data = JSON.parse(File.read(path))
      plan = from_h(data)
      unless plan.sha256 == data["sha256"] && plan.sha256 == expected_sha256
        raise ArgumentError, "#{path} doesn't match the plan recorded as #{expected_sha256.to_s[0, 12]} (hash mismatch)"
      end

      plan
    end

    # @param hash [Hash] {#to_h} output, String or Symbol keys
    # @return [AnalysisPlan]
    def self.from_h(hash)
      hash = hash.to_h.transform_keys(&:to_s)
      new(comparison: hash["comparison"] || {}, min_gain: hash["min_gain"], decision_rule: hash["decision_rule"] || {},
        sample_size: hash["sample_size"] || {}, stopping_rule: hash["stopping_rule"].to_s, created_at: hash["created_at"].to_s)
    end

    # @param comparison [Hash]
    # @param min_gain [Float, nil]
    # @param decision_rule [Hash]
    # @param sample_size [Hash]
    # @param stopping_rule [String]
    # @param created_at [String, nil] defaults to now
    def initialize(comparison:, min_gain:, decision_rule:, sample_size:, stopping_rule:, created_at: nil)
      stringify = ->(h) { JSON.parse(JSON.generate(h.to_h)) }
      super(comparison: stringify.call(comparison).freeze, min_gain: min_gain&.to_f,
            decision_rule: stringify.call(decision_rule).freeze, sample_size: stringify.call(sample_size).freeze,
            stopping_rule: stopping_rule.to_s, created_at: (created_at.nil? || created_at.empty?) ? Time.now.utc.iso8601(3) : created_at)
    end

    # @return [String] SHA-256 of the plan's canonical JSON
    def sha256
      Digest::SHA256.hexdigest(JSON.generate(canonical(to_h)))
    end

    # @return [Hash] "sha256" and "created_at": what a verdict records
    def reference
      {"sha256" => sha256, "created_at" => created_at}
    end

    # @return [Hash{String=>Object}]
    def to_h
      {"comparison" => comparison, "min_gain" => min_gain, "decision_rule" => decision_rule,
       "sample_size" => sample_size, "stopping_rule" => stopping_rule, "created_at" => created_at}
    end

    # Writes the plan with its hash
    # @param path [String]
    # @return [AnalysisPlan] self
    def write(path)
      File.write(path, JSON.pretty_generate(to_h.merge("sha256" => sha256)) + "\n")
      self
    end

    private

    def canonical(value)
      case value
      when Hash then value.map { |k, v| [k.to_s, canonical(v)] }.sort_by(&:first).to_h
      when Array then value.map { |v| canonical(v) }
      else value
      end
    end
  end
end
