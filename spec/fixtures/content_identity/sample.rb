# frozen_string_literal: true

# A capability whose content hash is pinned in spec/agentic/content_identity_spec.rb:
# the same on every Ruby agentic supports. Change this file and the pinned
# hash with it.
module ContentIdentitySample
  PROMPT = "Answer in one line."
  LIMITS = {max: 3, units: [:words, "lines"]}.freeze

  # A service the implementation delegates to
  module Formatter
    def self.call(text) = text.strip # trims
  end

  module Shouting
    def shout(text)
      text.upcase
    end
  end

  class Base
    attr_reader :calls

    def prefix
      "#{PROMPT} "
    end
  end

  class Tool < Base
    include Shouting

    def self.build = new

    def execute(inputs)
      {response: Formatter.call(prefix + shout(inputs[:prompt].to_s)), limit: LIMITS[:max]}
    end
  end

  RULE = ->(inputs) { inputs[:prompt].to_s.size <= 100 }

  SPEC = Agentic::CapabilitySpecification.new(name: "sample", description: "Sample", version: "1.0.0",
    inputs: {prompt: {type: "string", required: true}}, outputs: {response: {type: "string"}},
    rules: {"short prompts" => RULE})

  LAMBDA = ->(inputs) { {response: Formatter.call(PROMPT + inputs[:prompt].to_s)} }
end
