# frozen_string_literal: true

module Agentic
  module Verification
    # Python-specific verification strategy
    #
    # Extension point for Python-specific validation. Currently performs basic checks
    # (content + encoding). Users can subclass to add custom verification:
    # - Syntax checking (python -m py_compile)
    # - Linting (pylint, flake8)
    # - Type checking (mypy)
    class PythonArtifactVerificationStrategy < BasicArtifactVerificationStrategy
      def verify(artifact)
        # Run basic verification first
        basic_result = super
        return basic_result unless basic_result.passed?

        # Override this method to add Python-specific checks
        ArtifactVerificationResult.new(
          passed: true,
          message: "Python artifact verification passed (basic checks only)",
          details: basic_result.details.merge(
            type: :python_module,
            verification_level: :basic
          )
        )
      end
    end
  end
end
