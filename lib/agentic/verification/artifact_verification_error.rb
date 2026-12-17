# frozen_string_literal: true

module Agentic
  module Verification
    # Error raised when artifact verification fails
    class ArtifactVerificationError < StandardError
      attr_reader :verification_result

      def initialize(message, verification_result = nil)
        super(message)
        @verification_result = verification_result
      end
    end
  end
end
