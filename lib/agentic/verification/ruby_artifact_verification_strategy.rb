# frozen_string_literal: true

module Agentic
  module Verification
    # Ruby-specific verification strategy
    #
    # Extension point for Ruby-specific validation. Currently performs basic checks
    # (content + encoding). Users can subclass to add custom verification:
    # - Syntax checking (ruby -c)
    # - Linting (RuboCop)
    # - Dependency checking
    class RubyArtifactVerificationStrategy < BasicArtifactVerificationStrategy
      def verify(artifact)
        # Run basic verification first
        basic_result = super
        return basic_result unless basic_result.passed?

        # Override this method to add Ruby-specific checks
        ArtifactVerificationResult.new(
          passed: true,
          message: "Ruby artifact verification passed (basic checks only)",
          details: basic_result.details.merge(
            type: :ruby_class,
            verification_level: :basic
          )
        )
      end
    end
  end
end
