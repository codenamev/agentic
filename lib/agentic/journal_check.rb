# frozen_string_literal: true

module Agentic
  # Checks a verdict against the journals its trials came from (ADR-027's
  # authoritative records, #171). The ledger keeps what it read from them, so
  # an edit to the ledger file alone shows up as a difference here.
  #
  # CompositionLedger asks when it records a verdict and again when a person
  # approves one. It can't see an edit made to the ledger and the journals
  # alike, or an approval written into the file: keeping the records out of
  # the process's reach is ADR-027 Phase 2.
  class JournalCheck
    # What a trial's journal says, compared with what the ledger holds
    FIELDS = %w[passed failed completed truncated errored composition_id signature case source].freeze

    # @param verdict [Verdict]
    # @param trials [Array<Hash>] the ledger's records of the trials it cites
    def initialize(verdict, trials)
      @verdict = verdict
      @trials = trials
      @states = {}
    end

    # @return [Array<String>] where the verdict and its journals disagree;
    #   empty when they agree
    def problems
      gone, kept = @trials.partition { |trial| said(trial).nil? }
      found = []
      unless gone.empty?
        found << "#{gone.size} of its trials have no journal to check against (#{gone.first["journal"] || "none recorded"}): restore it, or run the trial again"
      end
      differ = kept.to_h { |trial| [trial["id"], FIELDS.reject { |field| trial[field] == said(trial)[field] }] }.reject { |_, fields| fields.empty? }
      found << "#{differ.size} of its trials differ from their journals (#{differ.values.flatten.uniq.join(", ")})" unless differ.empty?
      found << "its judge isn't the one its journals name" if kept.any? { |trial| said(trial)["judge"] && said(trial)["judge"] != @verdict.judge }
      found << "its plan isn't the one its run wrote" unless kept.map { |trial| File.dirname(trial["journal"], 2) }.uniq.all? { |run| plan?(run) }
      found
    end

    private

    # The trial as its own journal tells it, by the rule a fold uses
    # @return [Hash, nil] nil when there is no such journal, or no such trial in it
    def said(trial)
      @said ||= {}
      return @said[trial["id"]] if @said.key?(trial["id"])

      @said[trial["id"]] = read(trial)
    end

    def read(trial)
      path = trial["journal"]
      return nil unless path && File.file?(path)

      state = @states[path] ||= ExecutionJournal.replay(path: path)
      attempt = state.attempts.find { |a| a.id == trial["id"] }
      return nil unless attempt&.build && attempt.build[:composition]

      record = state.events.filter_map { |e| e[:record] if e[:event] == "trial_record" && e[:record].is_a?(Hash) }.find { |r| r[:trial_id] == trial["id"] } || {}
      score = {passed: record[:passed] == true, source: "trial judge"} if record[:scored]
      Outcome.classify(attempt.outcome, score).merge("composition_id" => Composition.from_h(attempt.build[:composition]).id,
        "signature" => attempt.build[:signature], "case" => record[:task_id]&.to_s, "source" => record[:source],
        "judge" => record[:judge] && JSON.parse(JSON.generate(record[:judge])))
    end

    # Whether a run directory's plan.json, when it has one, is the verdict's
    def plan?(run)
      path = File.join(run, "plan.json")
      !File.file?(path) || AnalysisPlan.read(path, expected_sha256: @verdict.plan["sha256"]).is_a?(AnalysisPlan)
    rescue ArgumentError, JSON::ParserError
      false
    end
  end
end
