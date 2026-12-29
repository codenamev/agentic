# frozen_string_literal: true

require "json"
require "zeitwerk"

# Zeitwerk is the single code loader for this gem: every constant under
# Agentic:: is autoloaded on first reference, including the CLI, so
# library consumers never pay for Thor or the tty-* UI stack at require
# time. Files must not require_relative their siblings - reference the
# constant and let the loader resolve it.
loader = Zeitwerk::Loader.for_gem

# Configure Zeitwerk to handle the CLI class name properly
loader.inflector.inflect(
  "cli" => "CLI",
  "ui" => "UI"
)

# The CLI is only autoloaded on demand (exe/agentic), never eager loaded
loader.do_not_eager_load("#{__dir__}/agentic/cli")

loader.setup

module Agentic
  class Error < StandardError; end

  class << self
    attr_accessor :logger
  end

  # Library etiquette: quiet by default. The CLI raises verbosity for
  # interactive use; library consumers opt in via Agentic.logger.level=
  self.logger ||= Logger.new($stdout, level: :warn)

  # Runtime configuration object, returned by Agentic.configuration
  class LegacyConfiguration
    attr_accessor :agent_store_path
    attr_reader :access_token, :api_base_url

    # @return [Array<Class>] RubyLLM tools every chat may call; AGENTIC_TOOLS
    #   (comma-separated Agentic::Tools::REGISTRY names) sets the default
    attr_accessor :tools

    # @return [Integer, nil] Most tool-asking model responses one task's chat
    #   may run (default 25, AGENTIC_TOOL_ROUNDS); past it the task fails with
    #   Errors::ToolRoundLimitError and is not retried. nil removes the limit
    attr_accessor :tool_rounds

    # @return [Integer, nil] Most tool calls run from one model response
    #   (default 50, AGENTIC_TOOL_CALLS); nil removes the limit
    attr_accessor :tool_calls

    # @return [Array<Hash{Symbol=>String,nil}>] Models besides the run's own
    #   that assembly shows evidence for and a person can approve, as {model:, provider:} (provider nil lets
    #   RubyLLM resolve it). Empty by default; AGENTIC_CANDIDATE_MODELS
    #   (comma-separated model names) sets it (ADR-025 point 5)
    attr_reader :candidate_models

    # @return [Integer] consecutive errored attempts, of any type, that open
    #   a composition's health breaker (CompositionLedger::Entry#breaker).
    #   Default 3, AGENTIC_BREAKER_THRESHOLD
    attr_reader :breaker_threshold

    # @return [Integer] seconds after its latest error that an open breaker
    #   lets an approved composition be tried again. Default 900,
    #   AGENTIC_BREAKER_COOLDOWN
    attr_reader :breaker_cooldown

    # @return [Array<Hash{String=>Object}>] the judges whose verdicts count
    #   (ADR-027's first outside item). Each entry pins one judge by at
    #   least the {JUDGE_FIELDS} of its identity; the trial runner prints
    #   the entry to paste. A verdict's judge matches an entry when it has
    #   every field the entry lists, with the same value. A verdict by any
    #   other judge is recorded but never counted: it neither recommends nor
    #   revokes. Empty by default, so nothing counts until a person lists a
    #   judge
    attr_reader :judges

    # @return [ProofLimits] the loosest plan a counted verdict may rest on
    attr_reader :proof_limits

    # Identity fields every entry in {#judges} must have. "model" may be nil
    # (a judge that uses none), and so may no other
    JUDGE_FIELDS = %w[version assertions_sha256 scorers model].freeze

    # Turns model names and {model:, provider:} hashes (String or Symbol
    # keys) into {model:, provider:} hashes, dropping blanks
    # @param models [Array<String, Hash>, String, nil]
    # @return [Array<Hash{Symbol=>String,nil}>]
    def self.normalize_candidate_models(models)
      Array(models).filter_map do |entry|
        model, provider = if entry.is_a?(Hash)
          entry = entry.transform_keys(&:to_sym)
          [entry[:model], entry[:provider]]
        else
          [entry, nil]
        end
        model = model.to_s.strip
        next if model.empty?

        {model: model, provider: (provider.nil? || provider.to_s.strip.empty?) ? nil : provider.to_s.strip}
      end
    end

    def initialize
      load_connection_from_env
      @agent_store_path = ENV["AGENTIC_AGENT_STORE_PATH"] || File.join(Dir.home, ".agentic", "agents")
      @tools = Tools.resolve(ENV["AGENTIC_TOOLS"])
      @tool_rounds = tool_limit_from_env("AGENTIC_TOOL_ROUNDS", RubyLlmChat::DEFAULT_TOOL_ROUNDS)
      @tool_calls = tool_limit_from_env("AGENTIC_TOOL_CALLS", RubyLlmChat::DEFAULT_TOOL_CALLS)
      self.candidate_models = ENV["AGENTIC_CANDIDATE_MODELS"].to_s.split(",")
      self.judges = []
      self.proof_limits = {}
      self.breaker_threshold = ENV.fetch("AGENTIC_BREAKER_THRESHOLD", 3)
      self.breaker_cooldown = ENV.fetch("AGENTIC_BREAKER_COOLDOWN", 900)
      @ruby_llm_settings = []
    end

    # @param count [Integer, String] at least 1
    # @return [void]
    # @raise [Errors::ConfigurationError] for anything else
    def breaker_threshold=(count)
      @breaker_threshold = positive_integer("breaker_threshold", count)
    end

    # @param seconds [Integer, String] at least 1
    # @return [void]
    # @raise [Errors::ConfigurationError] for anything else
    def breaker_cooldown=(seconds)
      @breaker_cooldown = positive_integer("breaker_cooldown", seconds)
    end

    # @param entries [Array<Hash>] judge identities whose verdicts count; see
    #   {#judges}
    # @return [void]
    # @raise [ArgumentError] for an entry that isn't a Hash with every one of
    #   {JUDGE_FIELDS}: a looser one could list judges nobody looked at
    def judges=(entries)
      @judges = Array(entries).map do |entry|
        entry = entry.is_a?(Hash) ? JSON.parse(JSON.generate(entry)) : {}
        missing = JUDGE_FIELDS.reject { |field| entry.key?(field) && (field == "model" || !entry[field].nil?) }
        unless missing.empty?
          raise ArgumentError, "a judge entry pins its #{JUDGE_FIELDS.join(", ")} (model may be nil); this one lacks #{missing.join(", ")}. " \
            "`agentic trial` prints the entry for a suite's judge"
        end

        entry.freeze
      end.freeze
    end

    # @param limits [ProofLimits, Hash{Symbol=>Object}] a Hash changes only
    #   the limits it names from ProofLimits' defaults
    # @return [void]
    # @raise [ArgumentError] for an unknown limit or a value that isn't one
    def proof_limits=(limits)
      @proof_limits = limits.is_a?(ProofLimits) ? limits : ProofLimits.new(**limits.to_h.transform_keys(&:to_sym))
    end

    # @param identity [Hash, nil] a verdict's judge
    # @return [Boolean] whether it matches an entry in {#judges}
    def judge_listed?(identity)
      identity = identity.to_h
      judges.any? { |entry| entry.all? { |key, value| identity.key?(key) && identity[key] == value } }
    end

    # @param models [Array<String, Hash>] model names, or {model:, provider:} hashes
    # @return [void]
    def candidate_models=(models)
      @candidate_models = self.class.normalize_candidate_models(models)
    end

    # Sets RubyLLM configuration for agentic's chats only. The block gets the
    # RubyLLM::Configuration agentic's context copies from the global one
    # (so `RubyLLM.configure` still applies), after the AGENTIC_* / OPENAI_*
    # overlay, so anything set here wins. Blocks accumulate in call order.
    #
    # @example An Anthropic key for agentic, not the whole process
    #   Agentic.configure do |c|
    #     c.ruby_llm { |r| r.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }
    #   end
    #
    # @yieldparam config [RubyLLM::Configuration] agentic's copy
    # @return [LegacyConfiguration] self, for chaining
    # @raise [ArgumentError] without a block
    def ruby_llm(&block)
      raise ArgumentError, "ruby_llm needs a block: c.ruby_llm { |config| ... }" unless block

      @ruby_llm_settings << block
      self
    end

    # A private RubyLLM context for agentic's chats: a copy of RubyLLM's
    # global configuration with agentic's OpenAI credentials laid over it,
    # then every {#ruby_llm} block. The global configuration is untouched.
    #
    # RubyLLM's own retries are off (max_retries 0, after the blocks):
    # agentic's RetryHandler is the one retry layer, and every attempt it
    # makes is journaled (ADR-027 point 6, #164).
    #
    # A custom base URL always gets its own OpenAI key (the agentic token, or
    # a placeholder local endpoints ignore), so a key from RubyLLM's global
    # configuration is never sent to another host.
    #
    # @return [RubyLLM::Context]
    def ruby_llm_context
      require "ruby_llm"

      RubyLLM.context do |config|
        config.openai_api_key = access_token if access_token
        if api_base_url
          config.openai_api_base = api_base_url
          config.openai_api_key = access_token || "local"
        end
        @ruby_llm_settings.each { |settings| settings.call(config) }
        config.max_retries = 0
      end
    end

    # Names of the RubyLLM providers agentic's context has credentials for
    # @return [Array<Symbol>]
    def configured_providers
      config = ruby_llm_context.config
      RubyLLM::Provider.providers.filter_map { |slug, klass| slug.to_sym if klass.configured?(config) }
    end

    # An explicitly assigned token is the caller's choice and goes wherever
    # they point api_base_url.
    def access_token=(token)
      @openai_env_token = false
      @access_token = token
    end

    # Pointing at another host drops an OPENAI_ACCESS_TOKEN picked up from the
    # environment: that key goes only to OpenAI or to OPENAI_BASE_URL.
    def api_base_url=(url)
      @api_base_url = url
      return unless @openai_env_token && url && url != @openai_token_home

      @access_token = nil
      @openai_env_token = false
      warn_dropped_openai_token("api_base_url")
    end

    # Verifies that the configuration can reach an LLM: an access token or a
    # custom base URL (local endpoints such as Ollama accept any token), or
    # at least one provider RubyLLM has credentials for (an Anthropic,
    # Gemini, ... key set through RubyLLM.configure or {#ruby_llm}).
    #
    # @return [LegacyConfiguration] self, for chaining
    # @raise [Errors::ConfigurationError] when no credentials are configured
    def validate!
      return self if access_token || api_base_url || configured_providers.any?

      raise Errors::ConfigurationError,
        "No LLM credentials configured. Set a provider key through RubyLLM " \
        "(RubyLLM.configure { |c| c.anthropic_api_key = ... }, or " \
        "Agentic.configure { |c| c.ruby_llm { |r| r.gemini_api_key = ... } }), " \
        "set AGENTIC_API_TOKEN (or OPENAI_ACCESS_TOKEN for OpenAI), or pair " \
        "AGENTIC_API_TOKEN with AGENTIC_API_BASE_URL for an OpenAI-compatible " \
        "or local endpoint"
    end

    private

    def positive_integer(name, given)
      value = Integer(given.to_s, exception: false)
      return value if value&.positive?

      raise Errors::ConfigurationError, "#{name} must be a positive integer, got #{given.inspect}"
    end

    # @param name [String] environment variable holding the limit
    # @param default [Integer] limit when the variable is unset or blank
    # @return [Integer, nil] the limit; nil for "off"
    # @raise [Errors::ConfigurationError] for anything but a positive integer or "off"
    def tool_limit_from_env(name, default)
      value = ENV[name].to_s.strip
      return default if value.empty?
      return nil if value.casecmp?("off")

      limit = Integer(value, exception: false)
      return limit if limit&.positive?

      raise Errors::ConfigurationError, "#{name} must be a positive integer or \"off\", got #{value.inspect}"
    end

    # Resolves token and base URL together, so the rule pairing them lives in
    # one place. AGENTIC_API_TOKEN is provider-neutral and goes wherever the
    # base URL points. OPENAI_ACCESS_TOKEN goes only to OpenAI or to the
    # OPENAI_BASE_URL its owner chose: once AGENTIC_API_BASE_URL names another
    # host (OpenRouter, a LAN Ollama box), an OpenAI key left in the shell must
    # not ride along.
    def load_connection_from_env
      agentic_token = env("AGENTIC_API_TOKEN")
      openai_token = env("OPENAI_ACCESS_TOKEN")

      if (url = env("AGENTIC_API_BASE_URL"))
        warn_dropped_openai_token("AGENTIC_API_BASE_URL") if openai_token && !agentic_token
        @access_token = agentic_token
        @api_base_url = url
      else
        @access_token = agentic_token || openai_token
        @api_base_url = env("OPENAI_BASE_URL")
        # Remember where an env OpenAI key may go, for api_base_url=
        @openai_env_token = agentic_token.nil? && !openai_token.nil?
        @openai_token_home = @api_base_url
      end
    end

    # @return [String, nil] the variable's value, or nil when unset or blank
    #   (`export X=` and empty CI secrets count as unset)
    def env(name)
      value = ENV[name]
      value unless value.nil? || value.strip.empty?
    end

    def warn_dropped_openai_token(source)
      Agentic.logger&.warn(
        "Not sending OPENAI_ACCESS_TOKEN to the #{source} host; " \
        "set AGENTIC_API_TOKEN (or access_token) for that endpoint"
      )
    end
  end

  class << self
    attr_writer :configuration, :observability_engine
    attr_reader :agent_capability_registry, :agent_assembly_engine, :agent_store
  end

  # Central coordinator for observability events, created lazily
  # @return [ObservabilityEngine] The engine instance
  def self.observability_engine
    @observability_engine ||= ObservabilityEngine.new
  end

  def self.configuration
    @configuration ||= LegacyConfiguration.new
  end

  def self.configure
    yield(configuration)
  end

  def self.client(config)
    LlmClient.new(config)
  end

  # Plan and execute a goal in one call - the 80% path
  #
  # Agents are assembled from the capability registry by default
  # (AssemblingAgentProvider), picking compositions from the ledger's
  # evidence. With a journal, the run is folded into the ledger when it
  # finishes, so the next run of the same goal starts from what survived
  # (ADR-025).
  #
  # @example Plan and execute a goal (illustrative: requires LLM credentials)
  #   result = Agentic.run("Summarize this week's support tickets", journal: "tickets.jsonl")
  #   puts result.results.values.map(&:output) if result.successful?
  #
  # @param goal [String] What you want done, in plain language
  # @param model [String, nil] Optional LLM model override
  # @param concurrency [Integer] Maximum number of tasks to run at once
  # @param journal [String, ExecutionJournal, nil] Journal the run (a path
  #   or a journal); needed for the ledger to learn from it
  # @param ledger [CompositionLedger, Boolean, nil] The evidence to choose
  #   from and fold into; false (or AGENTIC_LEDGER=off) runs without one
  # @param assembly [Boolean] false uses DefaultAgentProvider: plain LLM
  #   agents, no capabilities, no evidence
  # @return [PlanExecutionResult] The structured execution results
  # @raise [Errors::PlanningFailedError] when the LLM call for planning fails
  def self.run(goal, model: nil, concurrency: 5, journal: nil, ledger: nil, assembly: true)
    config = LlmConfig.new
    config.model = model if model

    registry = nil
    if assembly
      initialize_agent_assembly
      registry = agent_capability_registry
    end
    plan = TaskPlanner.new(goal, config, registry: registry).plan

    ledger = assembly ? CompositionLedger.resolve(ledger) : nil
    journal = ExecutionJournal.new(path: journal) if journal.is_a?(String)
    hooks = journal ? journal.lifecycle_hooks(ledger: ledger) : {}

    orchestrator = PlanOrchestrator.new(concurrency_limit: concurrency, lifecycle_hooks: hooks)
    plan.tasks.each { |task_def| orchestrator.add_task(task_def.to_task) }

    provider = assembly ? AssemblingAgentProvider.new(config, ledger: ledger) : DefaultAgentProvider.new(config)
    orchestrator.execute_plan(provider)
  end

  # Guards lazy initialization of the agent assembly system
  ASSEMBLY_LOCK = Mutex.new
  private_constant :ASSEMBLY_LOCK

  # Initialize the core agent self-assembly components
  #
  # Thread-safe: concurrent callers initialize the registry, store, and
  # assembly engine exactly once.
  def self.initialize_agent_assembly
    return if @agent_capability_registry

    ASSEMBLY_LOCK.synchronize do
      # Re-check inside the lock - another thread may have won the race
      return if @agent_capability_registry

      registry = AgentCapabilityRegistry.instance
      @agent_store = PersistentAgentStore.new(configuration.agent_store_path, registry)
      @agent_assembly_engine = AgentAssemblyEngine.new(registry, @agent_store)

      # The standard capabilities are defaults: they never replace one
      # already registered, so they can't conflict with yours. An error in
      # one still mustn't leave assembly half-built for the process: it is
      # raised once, after the system is up.
      failed = begin
        Capabilities.register_standard_capabilities
        nil
      rescue => e
        e
      end

      initialize_security

      # Assigned last: this ivar doubles as the initialized flag, so it must
      # only become visible once the store and engine are fully built
      @agent_capability_registry = registry

      logger.info("Initialized agent assembly system")
      if failed
        logger.error("Registering the standard capabilities failed: #{failed.message}")
        raise failed
      end
    end
  end

  # Returns agent assembly to its state before {.initialize_agent_assembly}:
  # an empty capability registry, and no agent store or assembly engine.
  # The next call that needs assembly starts it again, standard capabilities
  # included. For test suites, and for processes that register their
  # capabilities from scratch; agents already built keep theirs.
  #
  # @example Start every spec from a fresh registry (spec_helper.rb)
  #   RSpec.configure { |c| c.before { Agentic.reset_assembly! } }
  # @return [void]
  def self.reset_assembly!
    ASSEMBLY_LOCK.synchronize do
      AgentCapabilityRegistry.instance.clear
      @agent_capability_registry = nil
      @agent_store = nil
      @agent_assembly_engine = nil
    end
  end

  # Initialize security system with environment-appropriate settings
  def self.initialize_security
    env = ENV["AGENTIC_ENV"] || ENV["RAILS_ENV"] || ENV["RACK_ENV"] || "development"
    Security.initialize_for_environment(env)
    logger&.debug("Security initialized for #{env} environment (level: #{Security::Config.current_config[:sanitization_level]})")
  rescue => e
    logger&.warn("Failed to initialize security: #{e.message}")
    # Fallback to basic security configuration
    Security::Config.configure(sanitization_level: :basic)
  end

  # Register a capability with the system
  # @param capability [CapabilitySpecification] The capability to register
  # @param provider [CapabilityProvider] The provider for the capability
  # @return [CapabilitySpecification] The registered capability
  def self.register_capability(capability, provider)
    initialize_agent_assembly
    agent_capability_registry.register(capability, provider)
  end

  # Assemble an agent for a task
  # @param task [Task] The task to assemble an agent for
  # @param strategy [AgentCompositionStrategy, nil] The strategy to use
  # @param store [Boolean] Whether to use the agent store
  # @param use_llm [Boolean] Whether to use LLM-assisted strategy if no strategy provided
  # @return [Agent] The assembled agent
  def self.assemble_agent(task, strategy: nil, store: true, use_llm: false)
    initialize_agent_assembly

    # Use LLM-assisted strategy if requested and no strategy provided
    if use_llm && strategy.nil?
      strategy = LlmAssistedCompositionStrategy.new
    end

    agent_assembly_engine.assemble_agent(task, strategy: strategy, store: store)
  end

  # Create an LLM-assisted composition strategy
  # @param llm_config [LlmConfig, nil] The LLM config to use
  # @return [LlmAssistedCompositionStrategy] The strategy
  def self.llm_assisted_strategy(llm_config = nil)
    LlmAssistedCompositionStrategy.new(llm_config)
  end
end
