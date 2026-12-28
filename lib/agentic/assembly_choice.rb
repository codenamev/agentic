# frozen_string_literal: true

module Agentic
  # Why an assembled agent has the parts it has: the composition picked,
  # the signature (slot) it was picked for, who picked it and a one-line
  # reason (ADR-025 points 3 and 5). Attached to the agent as
  # {Agent#assembly}; the journal writes it as the agent_built event.
  #
  # @!attribute [r] composition
  #   @return [Composition] what the agent runs with
  # @!attribute [r] signature
  #   @return [String] the slot, see {Composition.signature}
  # @!attribute [r] chosen_by
  #   @return [String] "default", "evidence" or "store"
  # @!attribute [r] reason
  #   @return [String] one line, e.g. "a1b2c3d4e5f6 lost 0/1; trying 0f9e8d7c6b5a (untried)"
  # @!attribute [r] requested
  #   @return [Composition, nil] what was chosen, when it differs from what
  #     was attached (a part failed to attach); nil when they agree
  AssemblyChoice = Data.define(:composition, :signature, :chosen_by, :reason, :requested) do
    # @param composition [Composition] what the agent actually runs with
    # @param signature [String]
    # @param chosen_by [String, Symbol] one of {AssemblyChoice::CHOOSERS}
    # @param reason [String]
    # @param requested [Composition, nil] what was chosen, if different
    # @raise [ArgumentError] for an unknown chooser
    def initialize(composition:, signature:, chosen_by:, reason:, requested: nil)
      chosen_by = chosen_by.to_s
      choosers = self.class::CHOOSERS
      raise ArgumentError, "chosen_by must be one of #{choosers.join(", ")}, got #{chosen_by.inspect}" unless choosers.include?(chosen_by)

      requested = nil if requested&.id == composition.id
      super
    end

    # The same choice, recording what was attached when it differs from
    # what was chosen (ADR-027 point 9): the evidence goes to what ran
    # @param attached [Composition]
    # @return [AssemblyChoice]
    def attached(attached)
      return self if attached.id == composition.id

      self.class.new(composition: attached, signature: signature, chosen_by: chosen_by, reason: reason, requested: composition)
    end

    # @return [Boolean] whether a requested part failed to attach
    def mismatch?
      !requested.nil?
    end

    # The agent_built journal fields (task_id and description excluded)
    # @return [Hash]
    def to_journal
      fields = {composition_id: composition.id, signature: signature, composition: composition.to_h,
                chosen_by: chosen_by, reason: reason}
      return fields unless mismatch?

      fields.merge(parts_mismatch: true, requested_composition_id: requested.id, requested: requested.to_h)
    end
  end

  # Who can pick a composition
  AssemblyChoice::CHOOSERS = %w[default evidence store].freeze
end
