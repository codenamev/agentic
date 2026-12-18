# frozen_string_literal: true

module Agentic
  # Default strategy for agent composition
  class DefaultCompositionStrategy < AgentCompositionStrategy
    # Select capabilities based on requirements
    # @param requirements [Hash] The capability requirements
    # @param registry [AgentCapabilityRegistry] The capability registry
    # @return [Array<Hash>] The selected capabilities
    def select_capabilities(requirements, registry)
      selected = []

      # Sort requirements by importance (highest first)
      sorted_requirements = requirements.sort_by { |_, info| -info[:importance] }

      # Select capabilities for each requirement
      sorted_requirements.each do |name, info|
        # Find the capability in the registry
        capability = registry.get(name, info[:version_constraint])

        # Skip if not found
        next unless capability

        # Add to selected capabilities, unless an earlier requirement
        # already pulled it in as a dependency
        unless selected.any? { |sel| sel[:name] == capability.name }
          selected << {
            name: capability.name,
            version: capability.version
          }
        end

        # Add dependencies
        capability.dependencies.each do |dep|
          # Check if we already selected this dependency
          next if selected.any? { |sel| sel[:name] == dep[:name] }

          # Find the dependency in the registry
          dep_capability = registry.get(dep[:name], dep[:version])

          # Skip if not found
          next unless dep_capability

          # Add to selected capabilities
          selected << {
            name: dep_capability.name,
            version: dep_capability.version
          }
        end
      end

      # If no capabilities were selected, add a default text generation capability
      if selected.empty?
        default_capability = registry.get("text_generation")
        if default_capability
          selected << {
            name: default_capability.name,
            version: default_capability.version
          }
        end
      end

      selected
    end
  end
end
