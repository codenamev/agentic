# frozen_string_literal: true

module Agentic
  module Trials
    # Replay for E4 (#158): feed a recorded context to another model step by
    # step, and stop at the first meaningful difference.
    #
    # The recording is already in every trial journal: its trial_record
    # holds each request the run sent, byte for byte (one per tool round),
    # and the final output. Step i's context is request i; what the
    # recorded model did with it is request i + 1 (which carries its reply
    # and any tool results), or the final output after the last request.
    #
    # Sending a recorded payload to another model is provider-specific, so
    # it is not built in yet: pass a step callable. Without one, #run
    # raises NotImplementedError. The loop, the stop rule and the record of
    # how early a model departs are here, so E4 can run its self-baseline
    # (A against A's own recordings) with the same code as A against B.
    class Replay
      # One recorded step
      # @!attribute [r] index
      #   @return [Integer] 0-based
      # @!attribute [r] request
      #   @return [Hash] the recorded request ("hash", "provider", "payload", ...)
      # @!attribute [r] recorded
      #   @return [Hash, String] what followed: the next request, or the final output
      Step = Data.define(:index, :request, :recorded)

      # @param record [Hash] a trial_record (from a trial journal)
      # @return [Array<Step>]
      def self.steps(record)
        requests = Array(record["requests"])
        requests.each_with_index.map do |request, i|
          Step.new(index: i, request: request, recorded: requests[i + 1] || record["output"])
        end
      end

      # @param path [String] a trial journal (JSONL)
      # @return [Hash] its trial_record
      # @raise [ArgumentError] when the journal has none
      def self.load(path)
        line = File.foreach(path).map { |l| JSON.parse(l) }.find { |entry| entry["event"] == "trial_record" }
        line ? line["record"] : raise(ArgumentError, "#{path} has no trial_record")
      end

      # @param step [#call, nil] called with a Step; returns the replaying
      #   model's answer to step.request, in the same shape as step.recorded
      # @param compare [#call] called with (replayed, recorded); true when
      #   they agree. Defaults to equality after whitespace is squeezed
      def initialize(step: nil, compare: nil)
        @step = step
        @compare = compare || ->(a, b) { normalize(a) == normalize(b) }
      end

      # @param record [Hash] a trial_record
      # @return [Hash] "steps" recorded, "departed_at" (the first step
      #   that differed, nil when none did) and "replayed" (steps run)
      # @raise [NotImplementedError] without a step callable
      def run(record)
        raise NotImplementedError, "replay needs a step callable that sends a recorded request to a model (#158)" unless @step

        steps = self.class.steps(record)
        steps.each do |step|
          unless @compare.call(@step.call(step), step.recorded)
            return {"steps" => steps.size, "departed_at" => step.index, "replayed" => step.index + 1}
          end
        end
        {"steps" => steps.size, "departed_at" => nil, "replayed" => steps.size}
      end

      private

      def normalize(value)
        value.is_a?(String) ? value.split.join(" ") : Trials.canonical(value)
      end
    end
  end
end
