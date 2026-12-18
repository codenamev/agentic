# frozen_string_literal: true

module Agentic
  # Base class for agent composition strategies
  class AgentCompositionStrategy
    # Select capabilities based on requirements
    # @param requirements [Hash] The capability requirements
    # @param registry [AgentCapabilityRegistry] The capability registry
    # @return [Array<Hash>] The selected capabilities
    def select_capabilities(requirements, registry)
      raise NotImplementedError, "Subclasses must implement select_capabilities"
    end
  end
end
