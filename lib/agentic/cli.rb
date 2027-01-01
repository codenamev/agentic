# frozen_string_literal: true

require "thor"
require "json"
require "yaml"

module Agentic
  # Command Line Interface for Agentic
  class CLI < Thor
    class_option :verbose, type: :boolean, aliases: "-v", desc: "Enable verbose output"
    class_option :quiet, type: :boolean, aliases: "-q", desc: "Suppress output"
    class_option :config, type: :string, aliases: "-c", desc: "Specify config file"
    class_option :no_color, type: :boolean, desc: "Disable colored output"
    class_option :no_file_logging, type: :boolean, desc: "Disable file logging"
    class_option :log_path, type: :string, desc: "Custom path for observability logs"
    class_option :provider, type: :string,
      desc: "RubyLLM provider for --model (openai, anthropic, gemini, ollama, ...); defaults to the model's provider"

    def self.exit_on_failure?
      true
    end

    # Global logging configuration based on options
    def initialize(*args)
      super
      configure_logging
    end

    desc "version", "Display version information"
    def version
      version_box = UI.box(
        "Agentic",
        [
          "Version: #{UI.colorize(Agentic::VERSION, :green)}",
          "Ruby: #{UI.colorize(RUBY_VERSION, :blue)}",
          "Platform: #{UI.colorize(RUBY_PLATFORM, :yellow)}"
        ].join("\n"),
        padding: [1, 2, 1, 2],
        style: {border: {fg: :blue}}
      )
      puts version_box
    end

    desc "plan GOAL", "Create an execution plan for a goal"
    long_desc <<-LONGDESC
      Creates an execution plan for the given goal using the TaskPlanner.

      Example:
        $ agentic plan "Generate a market research report on AI trends"

      You can also save the plan to a file:
        $ agentic plan "Generate a market research report" --save plan.json

      Use a workspace for file generation tasks:
        $ agentic plan "Create a Ruby User class" --workspace /tmp/project --execute
    LONGDESC
    option :output, type: :string, aliases: "-o",
      enum: %w[json yaml text], default: "text",
      desc: "Output format (json, yaml, or text)"
    option :save, type: :string, aliases: "-s",
      desc: "Save plan to a file (defaults to plan-TIMESTAMP.json)"
    option :model, type: :string, aliases: "-m",
      desc: "LLM model to use (defaults to configuration)"
    option :no_interactive, type: :boolean,
      desc: "Skip interactive plan adjustment prompt"
    option :execute, type: :boolean,
      desc: "Execute the plan immediately after generation"
    option :workspace, type: :string, aliases: "-w",
      desc: "Workspace path for file generation tasks"
    def plan(goal)
      check_api_token!

      say UI.colorize("Creating plan for goal: #{goal}", :green) unless options[:quiet]

      # Configure the LLM
      config = LlmConfig.new
      config.model = options[:model] if options[:model]
      config.provider = options[:provider] if options[:provider]

      # Create and run the task planner with progress tracking
      execution_plan = begin
        if options[:quiet]
          TaskPlanner.new(goal, config, registry: planning_registry).plan
        else
          plan_with_progress_tracking(goal, config)
        end
      rescue Errors::PlanningFailedError => e
        # The progress observer has already shown the error when not quiet
        warn e.message if options[:quiet]
        exit 1
      end

      # Show the plan to the user
      unless options[:quiet]
        puts format_plan(execution_plan)
        puts
      end

      # Ask user if they want to adjust the plan
      if !options[:quiet] && !options[:no_interactive] && ask_user_for_plan_adjustment
        execution_plan = adjust_plan_with_user_input(execution_plan, config)
      end

      # Output the plan based on format option (only if saving to file or different format)
      if options[:save] || options[:output] != "text"
        output_plan(execution_plan, options)
      end

      # Ask user if they want to execute the plan
      if options[:execute] || (should_ask_for_execution? && ask_user_for_execution)
        execute_plan_immediately(execution_plan)
      end
    end

    desc "execute", "Execute a plan"
    long_desc <<-LONGDESC
      Executes a plan created by the 'plan' command.

      You can provide a plan file:
        $ agentic execute --plan plan.json

      Or pipe in a plan:
        $ cat plan.json | agentic execute --from-stdin

      Use a workspace for file generation tasks:
        $ agentic execute --plan plan.json --workspace /tmp/project

      Journal the run, and resume it after a crash or Ctrl+C without
      re-running (or re-paying for) the tasks that already finished:
        $ agentic execute --plan plan.json --journal run.jsonl
        $ agentic execute --plan plan.json --journal run.jsonl --resume

      When a run stops at :awaiting_human (a task needs a person, e.g. a
      provider auth failure), list the questions and resume with answers:
        $ agentic pending run.jsonl
        $ agentic execute --plan plan.json --journal run.jsonl --resume --answer TASK_ID="rotated the key"

      Agents are assembled from the capability registry, choosing each
      task's composition (capabilities and model) from the ledger's
      evidence; a journaled run is folded into the ledger when it ends.
      See 'agentic ledger show'. Opt out with --no-assembly (plain LLM
      agents) or --no-ledger (assemble, but neither read nor fold evidence).
    LONGDESC
    option :plan, type: :string, aliases: "-p",
      desc: "Path to a plan file"
    option :journal, type: :string, aliases: "-j",
      desc: "Append a durable execution journal (JSONL) to this path"
    option :resume, type: :boolean, default: false,
      desc: "Skip tasks the --journal already records as completed, reusing their outputs"
    option :answer, type: :array, banner: "TASK_ID=ANSWER",
      desc: "Answer a task paused for a human (needs --resume; give several as ID1=A ID2=B; see 'agentic pending')"
    option :from_stdin, type: :boolean,
      desc: "Read plan from stdin"
    option :async, type: :boolean, default: true,
      desc: "Execute tasks asynchronously"
    option :max_concurrency, type: :numeric, default: 10,
      desc: "Maximum concurrent tasks"
    option :file, type: :string, aliases: "-f",
      desc: "Output file path (defaults to result-TIMESTAMP.json)"
    option :model, type: :string, aliases: "-m",
      desc: "LLM model to use (defaults to configuration)"
    option :workspace, type: :string, aliases: "-w",
      desc: "Workspace path for file generation tasks"
    option :assembly, type: :boolean, default: true,
      desc: "Assemble agents from the capability registry (--no-assembly: plain LLM agents)"
    option :ledger, type: :boolean, default: true,
      desc: "Choose from and fold into the composition ledger (--no-ledger, or AGENTIC_LEDGER=off)"
    def execute
      check_api_token!

      # Validate resume flags before spending anything on the plan
      resume_state = load_resume_state
      answers = parse_answers(resume_state)

      # Load the plan
      plan_data = load_plan_data

      unless plan_data
        raise Thor::Error, "No plan provided. Use --plan FILE or --from-stdin"
      end

      # Initialize task instances from the plan
      tasks = initialize_tasks(plan_data)

      # Execute the tasks
      execute_tasks(tasks, resume_state: resume_state, answers: answers)
    end

    # Agent commands
    class AgentCommands < Thor
      desc "list", "List available agents"
      option :detailed, type: :boolean, aliases: "-d",
        desc: "Show detailed information"
      def list
        # Initialize agent assembly system
        Agentic.initialize_agent_assembly

        # Get stored agents
        agents = Agentic.agent_store.all

        if agents.empty?
          puts UI.box(
            "Available Agents",
            "No agents stored yet.\n\n" \
            "You can create a new agent with:\n" \
            "  #{UI.colorize("agentic agent create NAME --role=ROLE --purpose=PURPOSE", :blue)}",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :blue}}
          )
          return
        end

        output = ""
        agents.each do |agent|
          output += "#{UI.colorize(agent[:name], :blue)} (#{agent[:id]}):\n"
          output += "  Stored: #{agent[:timestamp]}\n"

          if options[:detailed]
            output += "  Role: #{agent[:agent][:role]}\n" if agent[:agent] && agent[:agent][:role]
            output += "  Purpose: #{agent[:agent][:purpose]}\n" if agent[:agent] && agent[:agent][:purpose]

            if agent[:capabilities] && !agent[:capabilities].empty?
              output += "  Capabilities:\n"
              agent[:capabilities].each do |capability|
                output += "    - #{capability[:name]} (v#{capability[:version]})\n"
              end
            end

            if agent[:metadata] && !agent[:metadata].empty?
              output += "  Metadata:\n"
              agent[:metadata].each do |key, value|
                output += "    - #{key}: #{value}\n" unless key.to_s == "requirements"
              end
            end
          else
            capabilities_count = agent[:capabilities] ? agent[:capabilities].size : 0
            output += "  Capabilities: #{capabilities_count}\n"
          end

          output += "\n"
        end

        puts UI.box(
          "Available Agents",
          output,
          padding: [1, 2, 1, 2],
          style: {border: {fg: :blue}}
        )
      end

      desc "create NAME", "Create a new agent"
      option :role, type: :string, required: true, desc: "Role of the agent"
      option :purpose, type: :string, required: true, desc: "Purpose of the agent"
      option :backstory, type: :string, desc: "Backstory for the agent"
      option :capabilities, type: :array, desc: "Capabilities to add to the agent"
      def create(name)
        # Initialize agent assembly system
        Agentic.initialize_agent_assembly

        # Create spinner for agent creation
        agent = UI.with_spinner("Creating agent: #{name}") do
          # Create new agent (Agent.build yields the configurable; Agent.new does not)
          agent = Agentic::Agent.build do |a|
            a.role = options[:role]
            a.purpose = options[:purpose]
            a.backstory = options[:backstory] || ""
          end

          # Add capabilities if specified
          options[:capabilities]&.each do |capability_name|
            agent.add_capability(capability_name)
          rescue => e
            Agentic.logger.warn("Failed to add capability: #{capability_name} - #{e.message}")
          end

          # Store the agent
          Agentic.agent_store.store(agent, name: name)

          agent
        end

        # Format capabilities list
        capabilities = agent.capabilities.keys.map { |c| "- #{c}" }.join("\n")
        capabilities = "None" if capabilities.empty?

        # Show success message with agent details
        details = [
          "Name: #{UI.colorize(name, :blue)}",
          "Role: #{UI.colorize(agent.role, :magenta)}",
          "Purpose: #{agent.purpose}",
          "Capabilities:\n#{capabilities}"
        ].join("\n")

        puts UI.box(
          "Agent Created",
          details,
          padding: [1, 2, 1, 2],
          style: {border: {fg: :green}}
        )
      end

      desc "show ID_OR_NAME", "Show details of a specific agent"
      def show(id_or_name)
        # Initialize agent assembly system
        Agentic.initialize_agent_assembly

        # Find the agent
        agent_config = nil
        Agentic.agent_store.all.each do |config|
          if config[:id] == id_or_name || config[:name] == id_or_name
            agent_config = config
            break
          end
        end

        unless agent_config
          puts UI.box(
            "Error",
            "Agent '#{UI.colorize(id_or_name, :yellow)}' not found.",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
          exit 1
        end

        # Format the agent details
        output = ""
        output += "ID: #{UI.colorize(agent_config[:id], :blue)}\n"
        output += "Name: #{UI.colorize(agent_config[:name], :blue)}\n"
        output += "Stored: #{agent_config[:timestamp]}\n"
        output += "Version: #{agent_config[:version]}\n\n"

        if agent_config[:agent]
          output += "Role: #{agent_config[:agent][:role]}\n" if agent_config[:agent][:role]
          output += "Purpose: #{agent_config[:agent][:purpose]}\n" if agent_config[:agent][:purpose]
          output += "Backstory: #{agent_config[:agent][:backstory]}\n" if agent_config[:agent][:backstory]
          output += "\n"
        end

        if agent_config[:capabilities] && !agent_config[:capabilities].empty?
          output += "Capabilities:\n"
          agent_config[:capabilities].each do |capability|
            output += "  - #{UI.colorize(capability[:name], :magenta)} (v#{capability[:version]})\n"
          end
          output += "\n"
        end

        if agent_config[:metadata] && !agent_config[:metadata].empty?
          output += "Metadata:\n"
          agent_config[:metadata].each do |key, value|
            next if key.to_s == "requirements" # Skip complex requirements object
            output += "  - #{key}: #{value}\n"
          end
        end

        puts UI.box(
          "Agent Details",
          output,
          padding: [1, 2, 1, 2],
          style: {border: {fg: :blue}}
        )
      end

      desc "delete ID_OR_NAME", "Delete an agent"
      def delete(id_or_name)
        # Initialize agent assembly system
        Agentic.initialize_agent_assembly

        # Create spinner for agent deletion
        success = UI.with_spinner("Deleting agent: #{id_or_name}") do
          Agentic.agent_store.delete(id_or_name)
        end

        if success
          puts UI.box(
            "Agent Deleted",
            "Agent #{UI.colorize(id_or_name, :blue)} has been deleted successfully.",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :yellow}}
          )
        else
          puts UI.box(
            "Error",
            "Agent #{UI.colorize(id_or_name, :blue)} could not be deleted. Please check the ID or name.",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
        end
      end

      desc "build ID_OR_NAME", "Build an agent from storage"
      def build(id_or_name)
        # Initialize agent assembly system
        Agentic.initialize_agent_assembly

        # Build the agent
        agent = begin
          UI.with_spinner("Building agent: #{id_or_name}") do
            Agentic.agent_store.build_agent(id_or_name)
          end
        rescue Errors::CapabilityNotFoundError => e
          puts UI.box(
            "Error",
            "Agent '#{UI.colorize(id_or_name, :yellow)}' could not be built: #{e.message}",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
          exit 1
        end

        unless agent
          puts UI.box(
            "Error",
            "Agent '#{UI.colorize(id_or_name, :yellow)}' not found or could not be built.",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
          exit 1
        end

        # Format capabilities list
        capabilities = agent.capabilities.keys.map { |c| "- #{c}" }.join("\n")
        capabilities = "None" if capabilities.empty?

        # Show success message with agent details
        details = [
          "Role: #{UI.colorize(agent.role, :magenta)}",
          "Purpose: #{agent.purpose}",
          "Capabilities:\n#{capabilities}"
        ].join("\n")

        puts UI.box(
          "Agent Built Successfully",
          details,
          padding: [1, 2, 1, 2],
          style: {border: {fg: :green}}
        )
      end
    end

    desc "agent", "Manage agents"
    subcommand "agent", AgentCommands

    # Configuration commands
    class ConfigCommands < Thor
      desc "list", "List configuration settings"
      CONFIG_FILE_NAME = ".agentic.yml"
      USER_CONFIG_PATH = File.join(Dir.home, CONFIG_FILE_NAME)
      PROJECT_CONFIG_PATH = File.join(Dir.pwd, CONFIG_FILE_NAME)

      desc "list", "List configuration settings"
      def list
        user_config = load_config(USER_CONFIG_PATH)
        project_config = load_config(PROJECT_CONFIG_PATH)

        # Format user config
        user_config_str = "User configuration (#{USER_CONFIG_PATH}):\n"
        user_config_str += format_config(user_config)

        # Format project config
        project_config_str = "Project configuration (#{PROJECT_CONFIG_PATH}):\n"
        project_config_str += format_config(project_config)

        # Format active config
        active_config_str = "Active configuration:\n"
        active_config_str += format_config(active_config)

        # Format environment variables
        env_vars_str = "Environment variables:\n"
        env_vars_str += Config.env_var_lines { |set|
          set ? UI.colorize("[SET]", :green) : UI.colorize("[NOT SET]", :red)
        }.join("\n")

        # Display in a box
        config_info = [
          user_config_str,
          "",
          project_config_str,
          "",
          active_config_str,
          "",
          env_vars_str
        ].join("\n")

        puts UI.box("Configuration", config_info, padding: [1, 2, 1, 2], style: {border: {fg: :blue}})
      end

      desc "get KEY", "Get a configuration setting"
      def get(key)
        config = active_config
        value = config[key]

        if value
          value_str = case value
          when true then UI.colorize("true", :green)
          when false then UI.colorize("false", :red)
          when String then "\"#{value}\""
          else value.to_s
          end

          puts UI.box(
            "Configuration Value",
            "#{UI.colorize(key, :blue)}: #{value_str}",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :green}}
          )
        else
          puts UI.box(
            "Error",
            "Key '#{UI.colorize(key, :yellow)}' not found in configuration",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
          exit 1
        end
      end

      # Keys that look like credentials (api_token, apiKey, api-key, client_secret,
      # db_password, credentials) and values shaped like an OpenAI key.
      # .agentic.yml is plain text, is not gitignored, and nothing reads a
      # token out of it, so storing one there is a leak with no payoff. The
      # key check is a substring match on purpose: a false positive costs a
      # rename, a false negative costs a secret
      CREDENTIAL_KEY = /token|key|secret|passw|credential/i
      CREDENTIAL_VALUE = /\Ask-[A-Za-z0-9_-]{16,}\z/

      desc "set KEY=VALUE", "Set a configuration setting"
      option :global, type: :boolean, aliases: "-g",
        desc: "Set in global user config instead of project config"
      def set(key_value)
        key, value = key_value.split("=", 2)

        unless value
          puts "Error: Invalid format. Use KEY=VALUE"
          exit 1
        end

        if key.match?(CREDENTIAL_KEY) || value.match?(CREDENTIAL_VALUE)
          puts UI.box(
            "Refusing to store a credential",
            "'#{key}' looks like a secret, and #{CONFIG_FILE_NAME} is a plain-text file " \
            "that nothing reads credentials from.\n\n" \
            "Set AGENTIC_API_TOKEN (or OPENAI_ACCESS_TOKEN) in the environment\n" \
            "instead, or use " \
            "Agentic.configure { |c| c.access_token = \"...\" } in code.",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :red}}
          )
          exit 1
        end

        path = options[:global] ? USER_CONFIG_PATH : PROJECT_CONFIG_PATH
        config = load_config(path) || {}

        # Convert string values to appropriate types
        value = case value.downcase
        when "true" then true
        when "false" then false
        when /^\d+$/ then value.to_i
        when /^\d+\.\d+$/ then value.to_f
        else value
        end

        config[key] = value
        save_config(path, config)

        puts UI.box(
          "Configuration Updated",
          "Set #{UI.colorize(key, :blue)} to #{UI.colorize(value.to_s, :green)} in #{path}",
          padding: [1, 2, 1, 2],
          style: {border: {fg: :green}}
        )
      end

      desc "init", "Initialize configuration"
      option :global, type: :boolean, aliases: "-g",
        desc: "Initialize global user config instead of project config"
      def init
        path = options[:global] ? USER_CONFIG_PATH : PROJECT_CONFIG_PATH

        if File.exist?(path)
          puts UI.box(
            "Configuration Exists",
            "Configuration already exists at #{UI.colorize(path, :blue)}",
            padding: [1, 2, 1, 2],
            style: {border: {fg: :yellow}}
          )
          return
        end

        config = {
          "model" => LlmConfig::DEFAULT_MODEL,
          "log_level" => "info"
          # Add other default configuration options here
        }

        save_config(path, config)

        # Format the config for display
        config_str = format_config(config)

        puts UI.box(
          "Configuration Initialized",
          "Created configuration at #{UI.colorize(path, :blue)}\n\n#{config_str}",
          padding: [1, 2, 1, 2],
          style: {border: {fg: :green}}
        )
      end

      private

      def load_config(path)
        return unless File.exist?(path)

        begin
          YAML.load_file(path)
        rescue => e
          puts "Error loading configuration from #{path}: #{e.message}"
          nil
        end
      end

      def save_config(path, config)
        # Create directory if it doesn't exist
        dir = File.dirname(path)
        FileUtils.mkdir_p(dir) unless File.directory?(dir)

        File.write(path, YAML.dump(config))
      end

      def active_config
        # Combine user and project configs, with project taking precedence
        user_config = load_config(USER_CONFIG_PATH) || {}
        project_config = load_config(PROJECT_CONFIG_PATH) || {}

        user_config.merge(project_config)
      end

      def format_config(config)
        if config.nil? || config.empty?
          "  #{UI.colorize("[empty]", :yellow)}\n"
        else
          config.map do |key, value|
            value_str = case value
            when true then UI.colorize("true", :green)
            when false then UI.colorize("false", :red)
            when String then "\"#{value}\""
            else value.to_s
            end

            "  #{UI.colorize(key, :blue)}: #{value_str}"
          end.join("\n") + "\n"
        end
      end
    end

    desc "config", "Configure Agentic settings"
    subcommand "config", ConfigCommands

    desc "capabilities", "Manage capability registry"
    subcommand "capabilities", Capabilities

    desc "ledger", "Inspect, fold into, or erase the composition ledger"
    subcommand "ledger", LedgerCommands

    desc "trial SUITE", "Run a task suite under a matrix of conditions (ADR-026)"
    long_desc <<-LONGDESC
      Runs every condition of MATRIX on every task of SUITE, REPETITIONS
      times, in a seeded random order, and judges each run in a separate
      process. Prints the design's power first and refuses a design too
      small for the declared effect (unless --underpowered), or one whose
      conditions send the model identical requests. --dry-run builds every
      request and sends none. Writes a manifest, one journal per trial and a
      summary under --out. Never folds into the ledger unless --fold.
    LONGDESC
    option :matrix, type: :string, required: true, desc: "Matrix of conditions (JSON or YAML)"
    option :repetitions, type: :numeric, default: 3, desc: "Runs per condition per task"
    option :budget, type: :numeric, desc: "USD; trials stop starting once journaled cost reaches it (required live)"
    option :seed, type: :numeric, desc: "Seed for the run order and the bootstrap (drawn and recorded when absent)"
    option :fold, type: :boolean, default: false, desc: "Fold the judged trials into the composition ledger"
    option :underpowered, type: :boolean, default: false, desc: "Run even if the design can't detect the declared effect"
    option :dry_run, type: :boolean, default: false, desc: "Build every condition's request without calling the model"
    option :out, type: :string, desc: "Output directory (default trials/SUITE-TIME)"
    # @param suite [String] path to the suite
    # @return [void]
    def trial(suite)
      result = Trials.run(suite: suite, matrix: options[:matrix], repetitions: options[:repetitions],
        budget: options[:budget], seed: options[:seed], fold: options[:fold], underpowered: options[:underpowered],
        dry_run: options[:dry_run], out: options[:out])
      say "Stopped at the budget" if result.status == :budget_stopped
    rescue Errors::TrialRefusedError => e
      raise Thor::Error, (["Trial refused:"] + e.reasons.map { |r| "  - #{r}" }).join("\n")
    end

    desc "pending JOURNAL", "List tasks in a journaled run that are waiting for a human answer"
    long_desc <<-LONGDESC
      Reads an execution journal and lists the tasks paused for a person
      (ADR-023), with the question each one asked. Answer them with:
        $ agentic execute --plan plan.json --journal JOURNAL --resume --answer TASK_ID=ANSWER
    LONGDESC
    def pending(journal)
      raise Thor::Error, "No journal at #{journal}" unless File.exist?(journal)

      state = ExecutionJournal.replay(path: journal)
      if state.awaiting_human.empty?
        say "No tasks are waiting for a human in #{journal}"
        return
      end

      say UI.colorize("#{state.awaiting_human.size} task(s) waiting for a human in #{journal}:", :yellow)
      state.awaiting_human.each do |task_id, pause|
        description = state.descriptions[task_id]
        say "  #{task_id}#{" (#{description})" if description}"
        if pause[:questions]
          pause[:questions].each { |question| say format_tool_question(question) }
        elsif pause[:question]
          say "    #{pause[:question]}"
        end
      end
      say ""
      say "Resume with: agentic execute --plan PLAN --journal #{journal} --resume --answer TASK_ID=ANSWER"
      if state.awaiting_human.values.any? { |pause| pause[:questions] }
        say "  (a tool question: --answer TASK_ID:QUESTION_ID=ANSWER; approvals take yes or no)"
      end
    end

    private

    # Asks the user if they want to adjust the plan
    # @return [Boolean] true if user wants to adjust, false otherwise
    def ask_user_for_plan_adjustment
      puts UI.colorize("Would you like to adjust this plan? (y/n)", :cyan)
      response = $stdin.gets&.chomp&.downcase
      response == "y" || response == "yes"
    end

    # Determines if we should ask the user about executing the plan
    # @return [Boolean] true if we should ask, false otherwise
    def should_ask_for_execution?
      !options[:quiet] && !options[:execute] && !options[:no_interactive]
    end

    # Asks the user if they want to execute the plan
    # @return [Boolean] true if user wants to execute, false otherwise
    def ask_user_for_execution
      puts
      puts UI.colorize("Would you like to execute this plan now? (y/n)", :cyan)
      response = $stdin.gets&.chomp&.downcase
      response == "y" || response == "yes"
    end

    # Executes a plan immediately (from plan command)
    # @param execution_plan [ExecutionPlan] The execution plan to execute
    def execute_plan_immediately(execution_plan)
      # Create workspace if path provided
      workspace = create_workspace_if_specified

      # Convert ExecutionPlan to tasks, carrying the declared graph along
      execute_tasks(build_task_graph(execution_plan.tasks, workspace: workspace))
    end

    # Builds executable tasks from plan definitions and resolves the graph
    # they declare against the tasks just built. Plan-local ids ("t1")
    # never reach the orchestrator: it keys on Task#id, so every edge is
    # handed over as the Task it points at. Flat plans come back with no
    # edges and run exactly as they did before graph fields existed.
    # @param definitions [Array<TaskDefinition>] The planned tasks
    # @param workspace [Workspace, nil] Shared workspace for file-generating tasks
    # @param inputs [Array<Hash>] Per-task input, positionally aligned with definitions
    # @return [Array<Array(Task, Array<Task>, Hash{String => Task})>] One
    #   [task, dependencies, needs] triple per definition, in plan order
    # @raise [Thor::Error] If the graph cannot be scheduled (dangling ids, cycles)
    def build_task_graph(definitions, workspace: nil, inputs: [])
      ExecutionPlan.new(definitions, nil).validate!

      by_id = {}
      built = definitions.each_with_index.map do |task_def, index|
        task = Task.new(
          description: task_def.description,
          agent_spec: task_def.agent,
          input: inputs[index] || {},
          workspace: workspace,
          capabilities: task_def.capabilities
        )
        by_id[task_def.id] = task if task_def.id
        [task_def, task]
      end

      built.map do |task_def, task|
        dependencies = task_def.depends_on.map { |id| by_id.fetch(id) }
        needs = task_def.needs.transform_values { |id| by_id.fetch(id) }
        [task, dependencies, needs, task_def.on_failure.to_sym]
      end
    rescue ExecutionPlan::InvalidPlanError => e
      raise Thor::Error, "Plan cannot be executed: #{e.message}"
    end

    # Shared execution logic for both execute command and immediate execution
    # @param graph [Array<Array(Task, Array<Task>, Hash{String => Task}, Symbol)>]
    #   The tasks to execute with their resolved edges (see #build_task_graph)
    # Replays the --journal when --resume is given
    # @return [ExecutionJournal::ReplayedState, nil] Prior state, or nil when not resuming
    def load_resume_state
      return nil unless options[:resume]

      path = options[:journal]
      raise Thor::Error, "--resume needs --journal PATH (the journal of the run to resume)" unless path
      raise Thor::Error, "No journal at #{path} to resume from" unless File.exist?(path)

      state = ExecutionJournal.replay(path: path)
      if state.damaged? && !options[:quiet]
        say UI.colorize("⚠ Journal #{path} has #{state.damage.size} damaged line(s); resuming from what survived", :yellow)
      end
      unless options[:quiet]
        say UI.colorize("Resuming: #{state.completed_task_ids.size} task(s) already completed in #{path}", :blue)
      end
      state
    end

    # Parses --answer TASK_ID=ANSWER pairs and checks them against the
    # replayed journal before anything runs, so a typo'd id fails fast
    # @param state [ExecutionJournal::ReplayedState, nil] Replayed journal
    # @return [Hash{String => String}, nil] Answers keyed by recorded task id
    def parse_answers(state)
      pairs = options[:answer]
      return nil if pairs.nil? || pairs.empty?
      raise Thor::Error, "--answer needs --resume --journal PATH (answers go to a paused run)" unless state

      answers = pairs.each_with_object({}) do |pair, answers|
        key, answer = pair.split("=", 2)
        task_id, question_id = key.to_s.split(":", 2)
        if task_id.to_s.empty? || answer.nil? || answer.strip.empty? || question_id&.empty?
          raise Thor::Error, "--answer must look like TASK_ID=ANSWER or TASK_ID:QUESTION_ID=ANSWER, got #{pair.inspect}"
        end
        if answers.key?(task_id) && (question_id.nil? || !answers[task_id].is_a?(Hash) || answers[task_id].key?(question_id))
          raise Thor::Error, "--answer given twice for #{key}"
        end
        if state.answered?(task_id)
          raise Thor::Error, "Task #{task_id} was already answered; a second answer needs a fresh pause"
        end
        unless state.awaiting_human?(task_id)
          raise Thor::Error, "No task awaiting a human with id #{task_id} (see 'agentic pending #{state.path}')"
        end

        if question_id
          (answers[task_id] ||= {})[question_id] = answer
        else
          answers[task_id] = answer
        end
      end
      check_tool_answers(state, answers)
    end

    # Fails fast on answers a tool-level pause can't take (unknown question
    # id, a value outside its choices), before anything runs
    # @return [Hash] The answers, unchanged
    def check_tool_answers(state, answers)
      answers.each do |task_id, answer|
        pause = state.awaiting_human[task_id]
        if pause[:questions]
          ToolAnswers.resolve(pause, answer)
        elsif answer.is_a?(Hash)
          raise Thor::Error, "Task #{task_id} paused without tool questions; answer it as #{task_id}=ANSWER"
        end
      rescue ArgumentError => e
        raise Thor::Error, "Task #{task_id}: #{e.message} (see 'agentic pending #{state.path}')"
      end
    end

    # One recorded tool question for 'agentic pending': its id and kind,
    # then the choices or fields it takes
    # @param question [Hash] Replayed question (symbol-keyed)
    # @return [String]
    def format_tool_question(question)
      kind = (question[:kind] == "approval") ? "approval, yes/no" : question[:kind]
      line = "    [#{question[:id]}] (#{kind}) #{question[:message]}"
      line += "\n      choices: #{question[:choices].join(", ")}" if question[:choices]
      Array(question[:fields]).each do |field|
        extra = field[:choices] ? " (#{field[:choices].join(", ")})" : ""
        line += "\n      field #{field[:name]}#{" (required)" if field[:required]}#{extra}"
      end
      line
    end

    # Tells the user how to answer when the run paused for a human
    # @param result [PlanExecutionResult] The finished run
    # @return [void]
    def announce_awaiting_human(result)
      return unless result.respond_to?(:status) && result.status == :awaiting_human
      return if options[:quiet]

      hint = options[:journal] ? "agentic pending #{options[:journal]}" : "re-run with --journal to answer"
      say UI.colorize("⏸ Paused: a task needs a human before it can re-run (#{hint})", :yellow)
    end

    # Says that a journaled run teaches the ledger nothing on its own: the
    # CLI passes no verdict source, so its trials are unjudged (ADR-027
    # point 1) and scores can't rise
    # @return [void]
    def announce_no_verdict_source
      return if options[:quiet] || !options[:journal] || run_ledger.nil?

      say UI.colorize("Ledger: this run had no verdict source, so its trials are unjudged and move no score. " \
        "Scores rise only when something judges a run (an evaluation, or trials run with --fold); see 'agentic ledger show'.", :yellow)
    end

    # Combines the observer's hooks with journal writing when --journal is set
    # @param observer_hooks [Hash] The execution observer's lifecycle hooks
    # @return [Hash] Hooks for the orchestrator
    def orchestrator_hooks(observer_hooks)
      return observer_hooks unless options[:journal]

      journal = ExecutionJournal.new(path: options[:journal])
      observer_hooks.merge(journal.lifecycle_hooks(observer_hooks, ledger: run_ledger))
    end

    # The ledger this run chooses from and folds into; nil with
    # --no-assembly, --no-ledger or AGENTIC_LEDGER=off
    # @return [CompositionLedger, nil]
    def run_ledger
      return @run_ledger if defined?(@run_ledger)

      @run_ledger = assembly? ? CompositionLedger.resolve(options.fetch(:ledger, true)) : nil
    end

    # @return [Boolean] whether agents are assembled (not --no-assembly)
    def assembly?
      options.fetch(:assembly, true) != false
    end

    # The agent provider for a run: assembly by default, DefaultAgentProvider
    # with --no-assembly
    # @param llm_config [LlmConfig]
    # @return [AssemblingAgentProvider, DefaultAgentProvider]
    def agent_provider(llm_config)
      assembly? ? AssemblingAgentProvider.new(llm_config, ledger: run_ledger) : DefaultAgentProvider.new(llm_config)
    end

    # The registry the planner chooses capabilities from (ADR-025 point 2)
    # @return [AgentCapabilityRegistry]
    def planning_registry
      Agentic.initialize_agent_assembly
      Agentic.agent_capability_registry
    end

    def execute_tasks(graph, resume_state: nil, answers: nil)
      say UI.colorize("Executing plan...", :green) unless options[:quiet]

      # Setup observability adapters for CLI execution
      setup_observability_adapters

      # Determine output format from file extension if provided
      output_format = determine_output_format(options[:file])

      # Create an execution observer for real-time feedback
      observer = ExecutionObserver.new(options.merge(output_format: output_format, holistic_display: true))

      # Setup the PlanOrchestrator with the observer's lifecycle hooks
      orchestrator = PlanOrchestrator.new(
        concurrency_limit: options[:max_concurrency] || 10,
        lifecycle_hooks: orchestrator_hooks(observer.lifecycle_hooks)
      )

      # Add tasks to the orchestrator with their declared edges, so
      # dependents wait for (and can read) what they depend on
      graph.each do |task, dependencies, needs, on_failure|
        orchestrator.add_task(task, dependencies, needs: needs.empty? ? nil : needs, on_failure: on_failure)
      end

      # Show the total number of tasks (and edges, when the plan has any)
      unless options[:quiet]
        edges = graph.sum { |_, dependencies, needs| (dependencies | needs.values).size }
        puts UI.colorize("Total tasks: #{graph.size}", :blue)
        puts UI.colorize("Dependencies: #{edges}", :blue) if edges.positive?
        puts
      end

      # Configure LLM for agent execution
      llm_config = LlmConfig.new
      llm_config.model = options[:model] if options[:model]
      llm_config.provider = options[:provider] if options[:provider]

      # Setup signal handler for graceful cancellation
      setup_cancellation_handler(orchestrator, observer)

      # Execute the plan
      begin
        result = orchestrator.execute_plan(agent_provider(llm_config), resume_from: resume_state, answers: answers)
        announce_awaiting_human(result)
        announce_no_verdict_source

        # Always save result to file
        save_result_to_file(result, options, observer)
      rescue Interrupt
        # Handle Ctrl+C gracefully - signal handler will take care of cleanup
        # This rescue is here just in case the signal doesn't propagate properly
        puts "\n#{UI.colorize("⚠", :yellow)} Execution interrupted"
        exit(130)
      end
    end

    # Adjusts the plan based on user input
    # @param execution_plan [ExecutionPlan] The original execution plan
    # @param config [LlmConfig] The LLM configuration
    # @return [ExecutionPlan] The adjusted execution plan
    def adjust_plan_with_user_input(execution_plan, config)
      puts UI.colorize("What adjustments would you like to make to the plan?", :cyan)
      puts UI.colorize("(Describe what you'd like to add, remove, or modify)", :dark)

      user_input = $stdin.gets&.chomp || ""

      return execution_plan if user_input.strip.empty?

      # Use LLM to adjust the plan based on user input
      adjusted_plan = UI.with_spinner("Adjusting plan based on your feedback") do
        adjust_plan_via_llm(execution_plan, user_input, config)
      end

      if adjusted_plan.equal?(execution_plan)
        puts UI.colorize("Could not apply that adjustment; keeping the original plan.", :yellow)
        return execution_plan
      end

      # Show the adjusted plan
      puts UI.colorize("\nAdjusted Plan:", :green)
      puts format_plan(adjusted_plan)
      changes = wiring_changes(execution_plan, adjusted_plan)
      if changes.any?
        puts UI.colorize("How the tasks are wired also changed:", :yellow)
        changes.each { |change| puts UI.colorize("  - #{change}", :yellow) }
      end
      puts

      adjusted_plan
    end

    # Uses LLM to adjust the plan based on user feedback. The plan goes to
    # the LLM in its own wire format (ExecutionPlan#to_h) and comes back
    # through TaskDefinition.from_hash, so ids, depends_on, needs, on_failure
    # and capabilities survive the round trip instead of being flattened.
    # An adjustment that fails, or that returns a graph the plan cannot run,
    # leaves the original plan in place.
    # @param execution_plan [ExecutionPlan] The original execution plan
    # @param user_feedback [String] The user's feedback for adjustments
    # @param config [LlmConfig] The LLM configuration
    # @return [ExecutionPlan] The adjusted execution plan, or the original
    def adjust_plan_via_llm(execution_plan, user_feedback, config)
      system_message = "You are an expert project planner. Your task is to adjust an existing execution plan based on user feedback."
      with_capabilities = execution_plan.tasks.any? { |task| task.capabilities.any? }

      user_message = <<~MSG
        Current Plan:
        #{JSON.pretty_generate(execution_plan.to_h)}

        User Feedback:
        #{user_feedback}

        Please adjust the plan based on the user's feedback. Maintain the same structure but modify tasks as requested.
        Keep each task's id, depends_on, needs and on_failure unless the feedback changes them; a new task gets a short, unique snake_case id, and a task with no id gets an empty one. Every id in depends_on and needs must belong to a task in the adjusted plan. In the adjusted plan, needs is a list of {name, task} pairs.
      MSG
      if with_capabilities
        user_message += "Keep each task's capabilities too. Use only capability names already in the plan; never invent one.\n"
      end

      task_properties = {
        id: {type: "string"},
        description: {type: "string"},
        agent: {
          type: "object",
          properties: {
            name: {type: "string"},
            description: {type: "string"},
            instructions: {type: "string"}
          },
          required: %w[name description instructions],
          additionalProperties: false
        },
        depends_on: {type: "array", items: {type: "string"}},
        needs: {
          type: "array",
          items: {
            type: "object",
            properties: {name: {type: "string"}, task: {type: "string"}},
            required: %w[name task],
            additionalProperties: false
          }
        },
        on_failure: {type: "string", enum: TaskDefinition::ON_FAILURE_POLICIES}
      }
      task_properties[:capabilities] = {type: "array", items: {type: "string"}} if with_capabilities

      schema = StructuredOutputs::Schema.new("adjusted_plan") do |s|
        s.array :tasks, items: {
          type: "object",
          properties: task_properties,
          required: task_properties.keys.map(&:to_s),
          additionalProperties: false
        }
        s.object :expected_answer do |o|
          o.string :format
          o.array :sections, items: {type: "string"}
          o.string :length
        end
      end

      messages = [
        {role: "system", content: system_message},
        {role: "user", content: user_message}
      ]

      llm_client = Agentic.client(config)
      response = llm_client.complete(messages, output_schema: schema)

      unless response.successful?
        Agentic.logger.error("Failed to adjust plan: #{response.error&.message || response.refusal}")
        return execution_plan
      end

      begin
        raise ArgumentError, "the adjustment is not a plan object" unless response.content.is_a?(Hash)

        tasks = Array(response.content["tasks"]).map { |task_data| adjusted_task_definition(task_data) }
        raise ArgumentError, "the adjustment returned no tasks" if tasks.empty?

        answer = response.content["expected_answer"]
        answer = if answer.is_a?(Hash) && answer["sections"].is_a?(Array)
          ExpectedAnswerFormat.from_hash(answer)
        else
          execution_plan.expected_answer
        end
        ExecutionPlan.new(tasks, answer).validate!
      rescue ArgumentError => e
        Agentic.logger.warn("Discarding plan adjustment, keeping the original plan: #{e.message}")
        execution_plan
      end
    end

    # What an adjustment changed that format_plan doesn't show: ordering,
    # named inputs, failure policy and capabilities. The user confirms
    # execution right after this, so each change is named, not judged.
    # Tasks are matched by id, or by description when they have none.
    # @param before [ExecutionPlan] The plan the user asked to adjust
    # @param after [ExecutionPlan] The adjusted plan
    # @return [Array<String>] One line per change, empty when there are none
    def wiring_changes(before, after)
      key = ->(task) { task.id || task.description }
      old_tasks = before.tasks.to_h { |task| [key.call(task), task] }
      new_tasks = after.tasks.to_h { |task| [key.call(task), task] }

      removed = (old_tasks.keys - new_tasks.keys).map { |name| "#{name}: no longer in the plan" }
      removed + new_tasks.flat_map do |name, task|
        old = old_tasks[name] || TaskDefinition.new(description: task.description, agent: task.agent)
        task_wiring_changes(old, task).map { |change| "#{name}: #{change}" }
      end
    end

    # @param old [TaskDefinition]
    # @param new [TaskDefinition]
    # @return [Array<String>]
    def task_wiring_changes(old, new)
      changes = []
      gone = old.dependencies - new.dependencies
      added = new.dependencies - old.dependencies
      changes << "no longer runs after #{gone.join(", ")}" if gone.any?
      changes << "now runs after #{added.join(", ")}" if added.any?

      (old.needs.keys | new.needs.keys).each do |input|
        from, to = old.needs[input], new.needs[input]
        next if from == to

        changes << (to ? "input #{input} now comes from #{to}" : "no longer gets input #{input} from #{from}")
      end

      unless old.on_failure == new.on_failure
        changes << "on_failure is #{new.on_failure} (was #{old.on_failure})"
      end

      dropped = old.capabilities - new.capabilities
      gained = new.capabilities - old.capabilities
      changes << "loses capabilities #{dropped.join(", ")}" if dropped.any?
      changes << "gains capabilities #{gained.join(", ")}" if gained.any?
      changes
    end

    # Reads one task of an adjusted plan from the LLM's wire shape into a
    # TaskDefinition: blank ids become nil (so a flat plan stays flat) and
    # the needs list of {name, task} pairs becomes the {name => id} hash
    # the plan format stores. A needs hash (the plan's own shape, which the
    # LLM may echo back from the prompt) is read as-is.
    # @param task_data [Hash] One task as the LLM returned it
    # @return [TaskDefinition]
    # @raise [ArgumentError] If the task has no description or no complete agent, or wires a needs name twice
    def adjusted_task_definition(task_data)
      agent = task_data["agent"] if task_data.is_a?(Hash)
      unless agent.is_a?(Hash) && %w[name description instructions].all? { |key| agent[key].is_a?(String) }
        raise ArgumentError, "adjusted task is not a task object with a complete agent: #{task_data.inspect}"
      end

      description = task_data["description"]
      unless description.is_a?(String) && !description.strip.empty?
        raise ArgumentError, "adjusted task has no description: #{task_data.inspect}"
      end

      needs = task_data["needs"]
      needs = needs.map { |name, task| {"name" => name, "task" => task} } if needs.is_a?(Hash)
      needs = Array(needs).select { |entry| entry.is_a?(Hash) && !entry["name"].to_s.strip.empty? && !entry["task"].to_s.strip.empty? }
      duplicates = needs.map { |entry| entry["name"] }.tally.select { |_, count| count > 1 }.keys
      raise ArgumentError, "adjusted task wires needs name(s) #{duplicates.join(", ")} more than once" if duplicates.any?

      needs = needs.to_h { |entry| [entry["name"], entry["task"]] }
      id = task_data["id"].to_s.strip
      TaskDefinition.from_hash(task_data.merge(
        "id" => (id unless id.empty?),
        "depends_on" => Array(task_data["depends_on"]).reject { |dep| dep.to_s.strip.empty? },
        "needs" => needs
      ))
    end

    # Configures logging based on command options
    def configure_logging
      if options[:verbose]
        Agentic.logger.level = :debug
        Agentic.logger.formatter = proc do |severity, datetime, progname, msg|
          color = case severity
          when "DEBUG" then :blue
          when "INFO" then :green
          when "WARN" then :yellow
          when "ERROR" then :red
          when "FATAL" then :red
          else :white
          end

          timestamp = UI.colorize(datetime.strftime("%Y-%m-%d %H:%M:%S"), :dark)
          severity_colored = UI.colorize(severity.ljust(5), color)

          "[#{timestamp}] #{severity_colored} : #{msg}\n"
        end
      elsif options[:quiet]
        Agentic.logger.level = :warn
      else
        Agentic.logger.level = :info
      end
    end

    # Checks that some provider has credentials (see
    # LegacyConfiguration#validate!) and raises a readable error if not
    def check_api_token!
      Agentic.configuration.validate!
    rescue Errors::ConfigurationError
      error_box = UI.box(
        "Configuration Error",
        "No LLM credentials configured.\n\n" \
        "agentic reaches providers through RubyLLM. Set one of:\n" \
        "- A provider key in RubyLLM: RubyLLM.configure { |c| c.anthropic_api_key = \"...\" }\n" \
        "  (or Agentic.configure { |c| c.ruby_llm { |r| r.anthropic_api_key = \"...\" } })\n" \
        "- OpenAI: AGENTIC_API_TOKEN (or OPENAI_ACCESS_TOKEN)\n" \
        "- An OpenAI-compatible host (e.g. OpenRouter): AGENTIC_API_TOKEN plus AGENTIC_API_BASE_URL\n" \
        "  (OPENAI_ACCESS_TOKEN is never sent to an AGENTIC_API_BASE_URL host)\n" \
        "- Local endpoint: AGENTIC_API_BASE_URL, which needs no token",
        style: {border: {fg: :red}},
        padding: [1, 2, 1, 2]
      )

      raise Thor::Error, error_box
    end

    # Outputs plan based on format options
    def output_plan(execution_plan, options)
      # Determine the save file path if --save is used
      save_path = nil
      output_format = options[:output]

      if options[:save]
        if options[:save] == "save" # Default value when --save is used without argument
          timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
          # Default to JSON when saving without explicit format for better structure
          if output_format == "text"
            output_format = "json"
            save_path = "plan-#{timestamp}.json"
          else
            extension = (output_format == "yaml") ? "yml" : output_format
            save_path = "plan-#{timestamp}.#{extension}"
          end
        else
          save_path = options[:save]
          # When saving to a file, prefer structured format over text for better usability
          if output_format == "text"
            output_format = "json"
          end
        end
      end

      output = case output_format
      when "json"
        JSON.pretty_generate(execution_plan.to_h)
      when "yaml"
        YAML.dump(execution_plan.to_h)
      else # text
        format_plan(execution_plan)
      end

      if save_path
        File.write(save_path, output)
        say UI.colorize("Plan saved to #{save_path}", :green) unless options[:quiet]
      else
        puts output unless options[:quiet]
      end
    end

    # Formats a plan for display
    # @param execution_plan [ExecutionPlan] The execution plan
    # @return [String] The formatted plan
    def format_plan(execution_plan)
      output = []
      output << UI.colorize("═" * 80, :blue)
      output << UI.colorize(" EXECUTION PLAN", :blue)
      output << UI.colorize("═" * 80, :blue)
      output << ""

      output << UI.colorize("Tasks:", :green)
      execution_plan.tasks.each_with_index do |task, index|
        # Wrap long descriptions to prevent formatting issues
        description = if task.description.length > 70
          "#{task.description[0..67]}..."
        else
          task.description
        end

        output << "  #{UI.colorize("#{index + 1}.", :blue)} #{description}"
        output << "     #{UI.colorize("Agent:", :dark)} #{UI.colorize(task.agent.name, :magenta)}"
        output << ""
      end

      output << UI.colorize("Expected Answer:", :green)
      output << "  #{UI.colorize("Format:", :dark)} #{UI.colorize(execution_plan.expected_answer.format, :yellow)}"

      # Handle long section lists safely
      if execution_plan.expected_answer.sections.empty?
        sections_display = UI.colorize("(none specified)", :dark)
      elsif execution_plan.expected_answer.sections.length > 3
        first_three = execution_plan.expected_answer.sections[0..2]
        remaining = execution_plan.expected_answer.sections.length - 3
        sections_display = "#{first_three.join(", ")} #{UI.colorize("(+#{remaining} more)", :dark)}"
      else
        sections_display = execution_plan.expected_answer.sections.join(", ")
      end

      output << "  #{UI.colorize("Sections:", :dark)} #{sections_display}"
      output << "  #{UI.colorize("Length:", :dark)} #{UI.colorize(execution_plan.expected_answer.length, :yellow)}"
      output << ""
      output << UI.colorize("═" * 80, :blue)

      output.join("\n")
    end

    # Loads plan data from file or stdin based on options
    def load_plan_data
      if options[:plan]
        JSON.parse(File.read(options[:plan]))
      elsif options[:from_stdin]
        stdin_content = $stdin.read
        $stdin.close unless $stdin.closed?
        JSON.parse(stdin_content)
      end
    end

    # Initializes task instances from plan data, resolving any dependency
    # graph the file declares. Plan files without graph fields (anything
    # written before ids existed, or by hand) load as flat plans.
    # @param plan_data [Hash] Parsed plan JSON
    # @return [Array<Array(Task, Array<Task>, Hash{String => Task})>] See #build_task_graph
    def initialize_tasks(plan_data)
      # Create workspace if path provided
      workspace = create_workspace_if_specified

      task_data = Array(plan_data["tasks"])
      definitions = task_data.map { |data| TaskDefinition.from_hash(data) }
      inputs = task_data.map { |data| data["input"] || {} }

      build_task_graph(definitions, workspace: workspace, inputs: inputs)
    end

    # Outputs execution result based on format options
    def output_result(result, options)
      output = case options[:output]
      when "json"
        JSON.pretty_generate(result.to_h)
      when "yaml"
        YAML.dump(result.to_h)
      else # text
        format_execution_result(result)
      end

      puts output unless options[:quiet]
    end

    # Formats execution result as text
    def format_execution_result(result)
      status_text = UI.status_text(result.status.to_s, result.status)
      execution_time = UI.format_duration(result.execution_time)

      output = "Execution Result:\n"
      output += "Status: #{status_text}\n"
      output += "Execution Time: #{execution_time}\n\n"

      output += "Tasks:\n"
      result.tasks.each do |task_id, task_data|
        task_result = result.task_result(task_id)
        status = task_result ? task_result.status : :pending

        status_indicator = UI.task_status_indicator(status)
        description = task_data[:description]

        output += "  #{status_indicator} #{description}\n"
      end

      # Create a box for the result
      UI.box(
        "Execution Summary",
        output,
        padding: [1, 2, 1, 2],
        style: {border: {fg: result.successful? ? :green : :yellow}}
      )
    end

    # Saves execution result to file if requested
    def save_result_to_file(result, options, observer = nil)
      # Determine the save file path - always save to a file
      save_path = if options[:file]
        # User specified a file path
        options[:file]
      else
        # Default filename with timestamp
        timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
        "result-#{timestamp}.json"
      end

      # Determine content format
      output_format = determine_output_format(save_path)

      # Generate content based on format
      content = if output_format == :json || !observer
        # Save as JSON (default behavior)
        JSON.pretty_generate(result.to_h)
      else
        # Use observer to generate format-specific content
        observer.generate_file_content(result, output_format)
      end

      # Save the content
      File.write(save_path, content)

      # Note: The execution observer already displays the save path in its summary,
      # so we don't need a duplicate message here
    end

    # Determines output format from file extension
    # @param file_path [String, nil] The file path
    # @return [Symbol] The detected format (:json, :markdown, :html, :text)
    def determine_output_format(file_path)
      return :text unless file_path

      extension = File.extname(file_path).downcase
      case extension
      when ".json"
        :json
      when ".md", ".markdown"
        :markdown
      when ".html", ".htm"
        :html
      when ".txt"
        :text
      when ".yaml", ".yml"
        :yaml
      else
        :text # Default fallback
      end
    end

    # Sets up signal handler for graceful cancellation
    # @param orchestrator [PlanOrchestrator] The plan orchestrator to cancel
    # @param observer [ExecutionObserver] The observer to notify of cancellation
    def setup_cancellation_handler(orchestrator, observer)
      Signal.trap("INT") do
        puts "\n#{UI.colorize("⚠", :yellow)} Cancellation requested..."

        # Notify observer of cancellation (sets flag)
        observer.handle_cancellation if observer.respond_to?(:handle_cancellation)

        # Cancel the plan execution
        orchestrator.cancel_plan

        # Show cancellation message
        puts UI.box(
          "Execution Cancelled",
          "Plan execution was cancelled by user request.\nPartial results may be available.",
          padding: [1, 2, 1, 2],
          style: {border: {fg: :yellow}}
        )

        exit(130) # Standard exit code for SIGINT
      end
    end

    # Setup observability adapters for CLI execution
    def setup_observability_adapters
      return if @observability_setup_attempted

      @observability_setup_attempted = true

      # Configure observability adapters based on CLI options
      cli_options = {
        quiet: options[:quiet],
        verbose: options[:verbose],
        color: !options[:no_color],
        enable_file_logging: !options[:no_file_logging],
        log_path: options[:log_path]
      }.compact

      # For execution mode, disable console adapter to prevent debug timestamps
      # The ProgressTracker provides clean output instead
      config = Observability::AdapterFactory.default_cli_config(cli_options)
      config[:console][:enabled] = false  # Disable console adapter for clean execution output

      # Configure adapters with console disabled
      Agentic.observability_engine.configure_adapters(config)

      unless options[:quiet]
        if Agentic.observability_engine.find_adapters(:file).any?
          file_adapter = Agentic.observability_engine.find_adapters(:file).first
          say UI.colorize("📁 Logging to: #{file_adapter.status[:log_path]}", :blue)
        end
      end
    end

    # Plans with dynamic progress tracking to show the user what's happening
    # @param goal [String] The goal to plan for
    # @param config [LlmConfig] The LLM configuration
    # @return [ExecutionPlan] The generated execution plan
    def plan_with_progress_tracking(goal, config)
      # Create simple, robust streaming observer
      observer = Streaming::StreamingPlanObserver.new(options)

      # Set up cancellation handler for planning
      setup_planning_cancellation_handler(observer)

      observer.planning_started(goal)

      begin
        # Create planner with observer
        planner = TaskPlanner.new(goal, config, observer: observer, registry: planning_registry)

        # Execute the planning process with observer callbacks
        execution_plan = planner.plan

        observer.planning_completed(execution_plan)
        execution_plan
      rescue Interrupt
        observer.planning_cancelled
        raise
      rescue => error
        observer.planning_failed(error.message)
        raise error
      end
    end

    # Sets up signal handler for graceful cancellation during planning
    # @param observer [Streaming::StreamingPlanObserver] The observer to notify
    def setup_planning_cancellation_handler(observer)
      Signal.trap("INT") do
        puts "\n#{UI.colorize("⚠", :yellow)} Cancellation requested during planning..."

        # Notify observer of cancellation
        observer.planning_cancelled

        exit(130) # Standard exit code for SIGINT
      end
    end

    # Creates a workspace if --workspace option is specified
    # @return [Workspace, nil] The workspace instance or nil if not specified
    def create_workspace_if_specified
      return nil unless options[:workspace]

      workspace_path = options[:workspace]
      refuse_records_in_workspace!(workspace_path)

      # Notify user of workspace creation
      unless options[:quiet]
        say UI.colorize("📁 Using workspace: #{workspace_path}", :blue)
      end

      # Create workspace (persistent by default for CLI usage)
      Workspace.new(workspace_path, persistent: true)
    end

    # Refuses to start when the journal, the ledger, the agent store or a
    # trial run's output (trials/ here, by default) would be inside the workspace, where the agent's artifacts could
    # overwrite them (ADR-027 outside items, #175)
    # @param workspace_path [String]
    # @return [void]
    # @raise [Thor::Error] naming each record and where it resolves
    def refuse_records_in_workspace!(workspace_path)
      trials = File.expand_path("trials") if Dir.glob("trials/*/manifest.json").any?
      OutsideRecords.check!(workspace_path, "trial output" => trials, "journal" => options[:journal], "ledger" => run_ledger&.path,
        "agent store" => Agentic.configuration.agent_store_path)
    rescue Errors::RecordInWorkspaceError => e
      raise Thor::Error, "Refusing to start: #{e.message}"
    end
  end
end
