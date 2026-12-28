# frozen_string_literal: true

require "json"
require "yaml"
require "digest"

module Agentic
  # The trial runner (ADR-026, #154): runs a task suite under a matrix of
  # conditions, scores each run in a separate judge process, and summarizes
  # what the conditions changed, with the uncertainty the design allows.
  #
  # Trials observe the assembly primitives; they don't act on them. Nothing
  # is folded into the composition ledger unless asked (`fold: true`).
  #
  # @example
  #   result = Agentic::Trials.run(suite: "suite.yml", matrix: "matrix.yml",
  #     repetitions: 3, budget: 5.0, dry_run: true)
  #   result.status # => :dry_run
  module Trials
    # Loads a suite and a matrix and runs them (see Runner#initialize for options)
    # @param suite [String] path to the suite (JSON or YAML)
    # @param matrix [String] path to the matrix (JSON or YAML)
    # @param options [Hash] Runner keyword arguments
    # @return [Runner::Result]
    # @raise [Errors::TrialRefusedError]
    def self.run(suite:, matrix:, **options)
      Runner.new(suite: Suite.load(suite), matrix: Matrix.load(matrix), **options).run
    end

    # Reads a JSON or YAML file into a Hash with String keys
    # @param path [String]
    # @return [Hash]
    # @raise [Errors::TrialRefusedError] when the file is missing or isn't a mapping
    def self.load_file(path)
      raise Errors::TrialRefusedError, "no file at #{path}" unless File.file?(path)

      text = File.read(path)
      data = (File.extname(path).downcase == ".json") ? JSON.parse(text) : YAML.safe_load(text, aliases: false)
      raise Errors::TrialRefusedError, "#{path} is not a mapping" unless data.is_a?(Hash)

      stringify(data)
    rescue JSON::ParserError, Psych::Exception => e
      raise Errors::TrialRefusedError, "#{path} does not parse: #{e.message[0, 120]}"
    end

    # @param value [Object]
    # @return [Object] the value with every Hash key a String
    def self.stringify(value)
      case value
      when Hash then value.to_h { |k, v| [k.to_s, stringify(v)] }
      when Array then value.map { |v| stringify(v) }
      else value
      end
    end

    # A stable SHA-256 of a JSON-able value: Hash keys are sorted at every
    # depth, so two equal structures hash the same whatever their key order.
    # @param value [Object]
    # @return [String] hex digest
    def self.digest(value)
      Digest::SHA256.hexdigest(JSON.generate(canonical(value)))
    end

    # @param value [Object]
    # @return [Object] the value with every Hash's keys sorted (as Strings)
    def self.canonical(value)
      case value
      when Hash then value.map { |k, v| [k.to_s, canonical(v)] }.sort_by(&:first).to_h
      when Array then value.map { |v| canonical(v) }
      when Symbol then value.to_s
      else value
      end
    end
  end
end
