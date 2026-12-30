# frozen_string_literal: true

require "simplecov"
SimpleCov.start do
  skip "/spec/"
  skip "/vendor/"
  # Current full-suite coverage is ~74.7%; keep the gate at the floor so it
  # blocks regressions, and ratchet it upward as coverage improves
  minimum_coverage 74

  group "Core", "lib/agentic/*.rb"
  group "CLI", "lib/agentic/cli/"
  group "Verification", "lib/agentic/verification/"
  group "Observability", "lib/agentic/observability/"
  group "Extensions", "lib/agentic/extension/"
  group "UI", "lib/agentic/ui/"
  group "Errors", "lib/agentic/errors/"
end

# Specs must never write to the real ~/.agentic: observability, the agent
# store and the ledger all default to paths under Dir.home, and some are
# computed when their files load. Point HOME at a scratch directory before
# agentic loads (SPEC_AGENTIC_HOME below covers the store and ledger).
require "tmpdir"
require "fileutils"
SPEC_HOME = Dir.mktmpdir("agentic-spec-user-home")
ENV["HOME"] = SPEC_HOME
at_exit { FileUtils.remove_entry(SPEC_HOME) if File.directory?(SPEC_HOME) }

require "agentic"

# Agentic requires RubyLLM lazily; load it up front so specs that stub_const
# RubyLLM::* replace single classes instead of creating (and later removing)
# the whole RubyLLM namespace
require "ruby_llm"

require "vcr"

# Give the test environment a fake credential so fail-fast configuration
# validation passes, and always the fake one: a real key in the shell
# (OPENAI_ACCESS_TOKEN) must never reach a request, a stub, or a failure
# message. VCR/WebMock intercept all HTTP anyway.
# Assembly stores agents and the ledger lives beside the store, so point
# both at a scratch directory instead of ~/.agentic
SPEC_AGENTIC_HOME = Dir.mktmpdir("agentic-spec-home")
at_exit { FileUtils.remove_entry(SPEC_AGENTIC_HOME) if File.directory?(SPEC_AGENTIC_HOME) }
Agentic.configure do |config|
  config.access_token = "test-token"
  config.agent_store_path = File.join(SPEC_AGENTIC_HOME, "agents")
end

# Load test factories
Dir[File.join(__dir__, "factories", "*.rb")].each { |f| require f }

VCR.configure do |config|
  config.cassette_library_dir = "spec/vcr_cassettes"
  config.hook_into :webmock
  config.filter_sensitive_data("<OPENAI_ACCESS_TOKEN>") { Agentic.configuration.access_token }
  # Fail loudly when a spec makes an unrecorded HTTP request instead of
  # silently hitting the real network (slow, flaky, and spends API credits)
  config.allow_http_connections_when_no_cassette = false
end

RSpec.configure do |config|
  # Include test factories
  config.include VerificationFactories
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = ".rspec_status"

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end

  # Filter out slow integration tests by default
  config.filter_run_excluding :slow unless ENV["RUN_SLOW_TESTS"]

  # A stray Kernel#exit (e.g. Thor aborting on a missing required option)
  # would otherwise abort the entire run mid-suite while still printing a
  # normal-looking summary; surface it as a regular example failure instead
  config.around(:each) do |example|
    example.run
  rescue SystemExit => e
    raise "Spec attempted to exit the process (status #{e.status})"
  end

  # The capability registry is a singleton, and a name and version you
  # registered can't be registered again with other content (ADR-027 point
  # 7). Specs register their own stubs under shared names ("summarize"
  # 1.0.0), so every example starts from a fresh registry through the
  # public reset, as a downstream suite would
  config.before(:each) { Agentic.reset_assembly! }

  # No judge counts unless a spec lists one (LegacyConfiguration#judges)
  config.before(:each) { Agentic.configuration.judges = [] }

  # The default proof limits, unless a spec lowers them (LegacyConfiguration#proof_limits)
  config.before(:each) { Agentic.configuration.proof_limits = {} }

  # VCR configuration
  config.around(:each, :vcr) do |example|
    name = example.metadata[:cassette_name] || example.full_description.downcase.gsub(/\W+/, "_")
    VCR.use_cassette(name) { example.call }
  end

  # Focus on specific tests
  config.filter_run_when_matching :focus
  config.run_all_when_everything_filtered = true

  # Show slowest examples
  config.profile_examples = 10
end
