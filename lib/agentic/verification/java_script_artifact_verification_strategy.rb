# frozen_string_literal: true

module Agentic
  module Verification
    # JavaScript-specific verification strategy
    #
    # Extension point for JavaScript-specific validation. Currently performs basic checks
    # (content + encoding). Users can subclass to add custom verification:
    # - Syntax checking (ESLint)
    # - Module resolution
    # - TypeScript type checking
    class JavaScriptArtifactVerificationStrategy < BasicArtifactVerificationStrategy
      def verify(artifact)
        # Run basic verification first
        basic_result = super
        return basic_result unless basic_result.passed?

        # Override this method to add JavaScript-specific checks
        ArtifactVerificationResult.new(
          passed: true,
          message: "JavaScript artifact verification passed (basic checks only)",
          details: basic_result.details.merge(
            type: :javascript_module,
            verification_level: :basic
          )
        )
      end
    end
  end
end
