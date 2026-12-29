# frozen_string_literal: true

module Agentic
  # Whether an exception came from the machine or the network rather than
  # from the composition: decided from its class's ancestry, where it is
  # caught, since the journal keeps only a name. The journal records the
  # answer (a line's "environment"), and {Outcome} reads it: such an error
  # moves no score.
  #
  # Anything not listed is the composition's failure (fail closed): a
  # missing file or a closed stream is a bug more often than an accident.
  module EnvironmentalCause
    # Kind => class names, looked up when asked so nothing is loaded for it
    CLASSES = {
      "timeout" => %w[Timeout::Error Async::TimeoutError Errno::ETIMEDOUT Faraday::TimeoutError],
      "network" => %w[SocketError OpenSSL::SSL::SSLError EOFError Faraday::ConnectionFailed Errno::ECONNRESET Errno::ECONNREFUSED
        Errno::ECONNABORTED Errno::EPIPE Errno::EHOSTUNREACH Errno::ENETUNREACH Errno::ENETDOWN],
      "machine" => %w[Errno::ENOSPC Errno::EDQUOT Errno::EMFILE Errno::ENFILE Errno::ENOMEM Errno::EROFS]
    }.freeze

    # Files a parsing error passes through on its way from RubyLLM's code
    PARSERS = %r{/json[-/][^/]*|/lib/ruby/\d[^/]*/(?!gems/)}

    module_function

    # @param error [Exception]
    # @return [String, nil] "timeout", "network" or "machine"; nil when it
    #   isn't environmental. An Errors::LlmError that wrapped another error
    #   answers for the one it wrapped (its context's :environment)
    def of(error)
      return error.context[:environment] if error.is_a?(Errors::LlmError)

      CLASSES.each do |kind, names|
        return kind if names.any? { |name| (klass = constant(name)) && error.is_a?(klass) }
      end
      nil
    end

    # Whether an untyped exception was raised by RubyLLM's own code while it
    # read a reply: what came back wasn't the provider's JSON (a captive
    # portal's or proxy's HTML page on a 200), so no model answered. An
    # exception from a tool or a capability starts in its own file. Ask only
    # about a call that RubyLLM made, and after its typed errors.
    # @param error [Exception]
    # @return [String, nil] "network", or nil
    def of_reply(error)
      home = Gem.loaded_specs["ruby_llm"]&.full_gem_path
      raised_in = Array(error.backtrace_locations).filter_map(&:absolute_path).find { |path| !path.match?(PARSERS) }
      "network" if home && raised_in&.start_with?(File.join(home, "lib") + File::SEPARATOR)
    end

    # @return [Module, nil] the constant, when it is loaded
    def constant(name)
      name.split("::").reduce(Object) do |scope, segment|
        return nil if scope.autoload?(segment) || !scope.const_defined?(segment, scope == Object)

        scope.const_get(segment)
      end
    end
  end
end
