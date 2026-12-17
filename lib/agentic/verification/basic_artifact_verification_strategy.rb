# frozen_string_literal: true

module Agentic
  module Verification
    # Basic verification strategy for unknown artifact types
    #
    # Performs minimal checks:
    # - Content is not empty
    # - Content has valid encoding (UTF-8)
    class BasicArtifactVerificationStrategy < ArtifactVerificationStrategy
      def verify(artifact)
        # Check content is not empty
        if artifact.content.nil? || artifact.content.empty?
          return ArtifactVerificationResult.new(
            passed: false,
            message: "Artifact content is empty",
            details: {artifact_name: artifact.name}
          )
        end

        # Check valid encoding
        unless artifact.content.valid_encoding?
          return ArtifactVerificationResult.new(
            passed: false,
            message: "Artifact content has invalid encoding",
            details: {
              artifact_name: artifact.name,
              encoding: artifact.content.encoding.name
            }
          )
        end

        ArtifactVerificationResult.new(
          passed: true,
          message: "Basic verification passed",
          details: {
            artifact_name: artifact.name,
            size: artifact.content.bytesize
          }
        )
      end
    end
  end
end
