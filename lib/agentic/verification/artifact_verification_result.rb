# frozen_string_literal: true

module Agentic
  module Verification
    # Result of artifact verification
    #
    # @attr_reader [Boolean] passed Whether verification passed
    # @attr_reader [String] message Verification message (success or failure details)
    # @attr_reader [Hash] details Additional verification details
    class ArtifactVerificationResult
      attr_reader :passed, :message, :details

      def initialize(passed:, message:, details: {})
        @passed = passed
        @message = message
        @details = details
      end

      # Check if verification passed
      # @return [Boolean] True if verification passed
      def passed?
        @passed
      end

      # Check if verification failed
      # @return [Boolean] True if verification failed
      def failed?
        !@passed
      end
    end
  end
end
