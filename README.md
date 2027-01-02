# Agentic

A Ruby gem, library and CLI, for agents that assemble themselves from small, reusable, composable parts. You seed it with a purpose and constraints; it picks capabilities (and other agents) from a versioned store, composes them, runs, observes what happened, and keeps what worked for next time. Plans, parts, and history stay readable and editable, inside boundaries you set. LLM calls go through [RubyLLM](https://rubyllm.com), so any provider it supports (OpenAI, Anthropic, Gemini, Ollama, OpenRouter, ...) works.

## What's New in v0.6.0

- **Upgrade before January 14, 2027, if you never picked a model.** OpenAI shuts down 0.5's default, `gpt-4o`, that day. The default is now `gpt-6-luna`, and `temperature` is sent only when you set it. If `agentic config init` wrote your config file, run `agentic config set model=gpt-6-luna`.
- **Only you change what runs.** agentic records evidence and recommends; nothing switches until you run `agentic ledger approve`. It no longer tries other models or versions by itself. See [How agentic learns from its runs](#how-agentic-learns-from-its-runs).
- **Completing a task isn't success any more.** A run counts only when something judges it: a trial, or an evaluation you pass in.
- **`agentic trial`** compares versions of an agent on your own tasks, with a plan fixed before the run, hidden checks and a budget. See [Running trials](#running-trials).
- **Breaking:** the ledger has a new format (your 0.5 file is kept as `ledger.json.v1`), every composition id changes, so 0.5's evidence is kept but not counted, and a failing call is retried in one place, not two. Details are in the [CHANGELOG](CHANGELOG.md#060---2027-01-01).

## What's New in v0.5.0

- **Agents learn from their runs.** Every task's agent is assembled from the capability registry, and the journal records what it ran with and why (`agent_built`). A ledger folds journals into a score per composition, and the next run picked from that evidence. (Since then, only a person changes what runs: the evidence recommends, and you approve.) See [How agentic learns from its runs](#how-agentic-learns-from-its-runs).
- **Cost on the record.** Journal lines carry the model and the USD cost when RubyLLM can price them, on failures as well as successes.
- **`agentic ledger`** shows scores and promotions, folds journals by hand, and forgets or resets evidence.
- **Breaking:** assembly is on by default (opt out with `assembly: false` / `--no-assembly`), and the parallel `Learning` stack is gone. The journal and the ledger replace it. Details are in the [CHANGELOG](CHANGELOG.md#050---2026-12-21).

## What's New in v0.4.0

- **Any provider.** Every model call goes through [RubyLLM](https://rubyllm.com). Pick one per call with `LlmConfig.new(model: "claude-sonnet-5-5", provider: :anthropic)`; credentials come from `RubyLLM.configure` or `Agentic.configure { |c| c.ruby_llm { ... } }`.
- **A smaller core.** About 7,800 lines of unreached subsystems are gone (the Performance framework, Configuration schemas, the Human Intervention Portal, CapabilityOptimizer, CriticFramework/AdaptationEngine, PlanOrchestratorConfig). Pausing for a human runs through the journal (`agentic pending`, `--resume --answer`).
- **Breaking changes**, from the `LlmConfig`/`LlmClient`/`LlmResponse` API to removed settings, are listed in the [CHANGELOG](CHANGELOG.md#040---2026-12-18).

Where it's headed: [WORLD.md](WORLD.md) and [ADR-024](.architecture/decisions/adrs/ADR-024-reorient-around-the-assembly-loop.md).

## Demo Video

<div>
    <a href="https://www.loom.com/share/278bc1749f68480fa8a0a3a6658a0291">
      <p>Agentic Gem v0.2.0 Release - Watch Video</p>
    </a>
    <a href="https://www.loom.com/share/278bc1749f68480fa8a0a3a6658a0291">
      <img style="max-width:300px;" src="https://cdn.loom.com/sessions/thumbnails/278bc1749f68480fa8a0a3a6658a0291-2146dcc57ee7b47f-full-play.gif">
    </a>
  </div>

## Installation

Install the gem and add to the application's Gemfile by executing:

```bash
$ bundle add agentic
```

If bundler is not being used to manage dependencies, install the gem by executing:

```bash
$ gem install agentic
```

## Usage

### Command-Line Interface

Agentic comes with a rich command-line interface featuring colored output, spinners for long-running tasks, and progress tracking:

```bash
# Display version information
$ agentic version

# Configuration Management
$ agentic config init                               # Initialize configuration
$ agentic config init --global                      # Initialize global configuration
$ agentic config list                               # List all configuration settings
$ agentic config get model                          # Get a specific configuration value
$ agentic config set model=gpt-6-luna               # Configure the default model

# Plan Creation and Execution
$ agentic plan "Generate a market research report on AI trends"          # Create a plan
$ agentic plan "Write a blog post about Ruby" --save plan.json           # Save plan to file
$ agentic plan "Research quantum computing" --output json                # Output in JSON format
$ agentic plan "Analyze market trends" --model gpt-6-luna                # Use a specific model
$ agentic plan "Create documentation" --execute                          # Create and execute immediately
$ agentic plan "Research topics" --no-interactive                        # Skip interactive prompts

$ agentic execute --plan plan.json                  # Execute a saved plan
$ agentic execute --from-stdin                      # Read plan from stdin
$ agentic execute --max-concurrency 5               # Limit concurrent tasks
$ agentic execute --file results.json               # Save results to specific file

# Agent Management
$ agentic agent list                                # List available agents
$ agentic agent list --detailed                    # List with detailed information
$ agentic agent create "ResearchAgent" \            # Create a new agent
    --role="Research Assistant" \
    --purpose="Conduct thorough research" \
    --capabilities=text_generation,web_search
$ agentic agent show "ResearchAgent"                # Show agent details
$ agentic agent build "ResearchAgent"               # Build an agent from storage
$ agentic agent delete "ResearchAgent"              # Delete an agent

# Capability Management
$ agentic capabilities list                         # List available capabilities
$ agentic capabilities show text_generation         # Show capability details
$ agentic capabilities search generation            # Search for capabilities
```

The CLI provides real-time feedback with spinners for long-running operations, colored status updates, and detailed progress tracking. It supports both global and project-specific configuration, allowing you to customize the behavior for different projects.

### Programmatic API

To use Agentic in your Ruby code:

#### Basic Usage

```ruby
require 'agentic'

# Configure an OpenAI API key (see Configuration for other providers)
Agentic.configure do |config|
  config.access_token = 'your_openai_api_key'
end

# Create a TaskPlanner instance with a goal
planner = Agentic::TaskPlanner.new("Write a blog post about Ruby on Rails")

# Generate the plan
plan = planner.plan

# Display the plan
puts plan.to_s

# Or access the structured data
plan.tasks.each do |task|
  puts "Task: #{task.description}"
  puts "Agent: #{task.agent.name}"
end
```

#### Working with Agents

```ruby
# Create an agent with specific configuration
agent = Agentic::Agent.build do |a|
  a.name = "ResearchAgent"
  a.role = "Research Assistant"
  a.instructions = "Conduct thorough research on the given topic"
end

# Configure the LLM
config = Agentic::LlmConfig.new(
  model: "gpt-6-luna"
)

# Create a task
task = Agentic::Task.new(
  description: "Research the latest trends in Ruby on Rails",
  agent_spec: {
    "name" => "ResearchAgent",
    "description" => "An agent that performs research",
    "instructions" => "Research the given topic thoroughly"
  }
)

# Execute the task with the agent
result = task.perform(agent)

# Check the result
if result.successful?
  puts "Task completed successfully!"
  puts result.output
else
  puts "Task failed: #{result.failure.message}"
end
```

#### Plan Orchestration

```ruby
# Create an orchestrator
orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 5)

# Add tasks (each with its own agent - see the next section for providers)
collect = Agentic::Task.new(
  description: "collect entries",
  agent_spec: {"name" => "Collector", "instructions" => "collect"}
)
report = Agentic::Task.new(
  description: "write the report",
  agent_spec: {"name" => "Reporter", "instructions" => "report"}
)
orchestrator.add_task(collect, agent: ->(_task) { %w[alpha beta gamma] })
orchestrator.add_task(report, [collect], agent: ->(task) { "#{task.previous_output.size} entries reported" })

# Execute the plan
result = orchestrator.execute_plan

# Process the results
if result.successful?
  puts "Plan executed successfully!"
else
  puts "Plan execution had issues: #{result.status}"
  result.results.each do |task_id, task_result|
    if task_result.failed?
      puts "Task #{task_id} failed: #{task_result.failure.message}"
    end
  end
end
```

### Passing work to the orchestrator directly

You don't need an agent provider to run a plan. Tasks carry an arbitrary
`payload`, accept their agent (or a bare callable) directly, and receive the
outputs of the tasks they depend on:

```ruby
# Stand-ins for your app's objects:
module OrderApi
  def self.fetch(id) = {id: id, status: "shipped"}
end
module Mailer
  def self.deliver(order) = "notified customer for order #{order[:id]}"
end
order_id = 42

orchestrator = Agentic::PlanOrchestrator.new

fetch = Agentic::Task.new(
  description: "fetch the order",
  agent_spec: {"name" => "Fetcher", "instructions" => "fetch"},
  payload: order_id                       # any domain object, opaque to the framework
)
notify = Agentic::Task.new(
  description: "notify the customer",
  agent_spec: {"name" => "Notifier", "instructions" => "notify"}
)

# A callable receives the Task itself; its return value becomes the output
orchestrator.add_task(fetch, agent: ->(task) { OrderApi.fetch(task.payload) })

# Dependencies pipe their outputs into dependents
orchestrator.add_task(notify, [fetch], agent: ->(task) {
  Mailer.deliver(task.output_of(fetch))   # or task.dependency_outputs
})

result = orchestrator.execute_plan        # no provider needed
```

A plan-wide block acts as an agent factory when you do want one place that
builds agents: `orchestrator.execute_plan { |task| build_agent_for(task) }`.

Dependencies can be **named**, so they're declared and consumed under one
word, and single-dependency chains have a shorthand:

```ruby
orchestrator = Agentic::PlanOrchestrator.new
new_task = ->(name) { Agentic::Task.new(description: name, agent_spec: {"name" => name, "instructions" => name}) }
commits, debt, digest = new_task["commits"], new_task["debt"], new_task["digest"]

orchestrator.add_task(commits, agent: ->(_t) { 12 })
orchestrator.add_task(debt, agent: ->(_t) { 3 })
orchestrator.add_task(digest, needs: {shipped: commits, owed: debt}, agent: ->(task) {
  "#{task.needs.shipped} commits shipped, #{task.needs.owed} TODOs owed"
})

previous_verse, next_verse = new_task["first verse"], new_task["second verse"]
orchestrator.add_task(previous_verse, agent: ->(_t) { "an old pond" })
orchestrator.add_task(next_verse, [previous_verse], agent: ->(task) {
  "#{task.previous_output} / a frog leaps in"   # the sole dependency's output
})
```

Capability contracts can constrain values beyond type and presence —
`enum: %w[standard express]`, `min:`/`max:` bounds, `non_empty: true` for
strings and arrays, and cross-field `rules:` checked over the whole input
(`rules: {"express max 10 items" => ->(i) { i[:speed] != "express" || i[:quantity] <= 10 }}`).
`ValidationError#expectations` carries the declared contract for each
violated key, so error messages can name what would have been legal.

The `task_slot_acquired` lifecycle hook fires when a task obtains a
concurrency slot (with `waited:` time), separating queue wait from run
time; retry policies consult an error's own `retryable?` verdict before
falling back to the `retryable_errors` list, and backoff jitter is on by
default so fleets don't retry in lockstep (`backoff_jitter: :full` draws
uniformly from `[0, delay]` for the hardest herd-flattening).

`PlanOrchestrator#graph` returns a frozen snapshot of the plan's topology
— including `graph[:order]` (topological sort), `graph[:edges]` (labeled
by `needs:` names), and `graph[:stats]` (per-task depth, max depth, max
fan-in) — for tools that render, review, or analyze plans.
`Agentic::RateLimit` is a credential-scoped ceiling shareable across
plans and clients (`Agentic::LlmClient.new(config, limiter: rate_limit)`):
concurrent by default, a rolling-window quota with
`RateLimit.new(30, per: 60)`, or both laws at once via composition —
`quota.and(pool)`. Cross-field rules may be structured —
`rules: {air_weight_limit: {message: "...", fields: [:mode, :weight], check: ->(i) {...}}}` —
and `ValidationError#rule_violations` reports each broken rule with its
identifier, message, and the fields it reads.
`CapabilitySpecification#to_json_schema` emits a contract side as
draft-07 JSON Schema for OpenAPI and validator toolchains; journal
replays expose per-task `durations` keyed by description (performance
baselines for free); and retry policies accept an injected `rng:` for
reproducible jitter timing.

### The concurrency contract

Tasks run as fibers inside an [async](https://github.com/socketry/async)
reactor. That means:

- **IO-bound tasks scale nearly perfectly.** LLM calls, HTTP requests,
  `sleep`, database queries — anything that waits on IO yields to other
  tasks. Twenty 200ms API calls at `concurrency_limit: 20` take ~200ms of
  wall clock, not 4 seconds (see `examples/latency_lab.rb` for the measured
  curve).
- **CPU-bound tasks do not parallelize.** Fibers share one thread; parsing,
  hashing, and number crunching gain nothing from a higher concurrency
  limit. If your tasks are compute, the limit is a queue, not a speedup.
- `execute_plan` composes with a running reactor: called inside `Async`
  (e.g. under Falcon), it joins the current event loop instead of nesting
  a new one; standalone, it creates its own and blocks until done.

### Lifecycle hooks

`PlanOrchestrator.new(lifecycle_hooks: {...})` takes a hash of callables
keyed by hook name. Every hook has a no-op default, so pass only the ones
you want. All seven fire at task boundaries and receive keyword arguments:

| Hook | Fires | Keyword arguments |
| --- | --- | --- |
| `before_task_execution` | when a task is scheduled (it may still queue for a slot) | `task_id:`, `task:` |
| `task_slot_acquired` | when the task obtains a concurrency slot | `task_id:`, `task:`, `waited:` (seconds spent queued) |
| `before_agent_build` | before the task's agent is resolved | `task_id:`, `task:` |
| `after_agent_build` | after the agent is resolved | `task_id:`, `task:`, `agent:`, `build_duration:` |
| `after_task_success` | after the task returns a successful result | `task_id:`, `task:`, `result:`, `duration:` |
| `after_task_failure` | after a failed result (or an unexpected exception), before retry and intervention policy run | `task_id:`, `task:`, `failure:`, `duration:` |
| `plan_completed` | once every task has settled | `plan_id:`, `status:`, `execution_time:`, `tasks:`, `results:` |

Hooks run inline on the task's fiber. Anything slower than a hash insert
should hand off (enqueue onto an `Async::Queue`, say), or it stalls the
task that called it. Accept `**` in your lambdas so a hook keeps working
when a later version adds a keyword.

```ruby
timings = Hash.new { |h, k| h[k] = {} }

orchestrator = Agentic::PlanOrchestrator.new(
  concurrency_limit: 5,
  lifecycle_hooks: {
    task_slot_acquired: ->(task_id:, waited:, **) { timings[task_id][:queued] = waited },
    after_task_success: ->(task_id:, duration:, **) { timings[task_id][:ran] = duration },
    after_task_failure: ->(task_id:, failure:, duration:, **) {
      timings[task_id].merge!(ran: duration, failure: failure)
    },
    plan_completed: ->(status:, execution_time:, **) {
      puts "#{status} in #{execution_time.round(2)}s: #{timings.inspect}"
    }
  }
)
```

Hooks are a construction-time seam, not a registry: to combine yours with
hooks another component provides (`ExecutionJournal#lifecycle_hooks` builds
a set), wrap both callables in one lambda that calls each.

### When to reach for which layer

Start with **capabilities** — lambdas with declared contracts — and call
them directly. Add the **orchestrator** when you have an actual queue:
many independent items, or tasks with dependencies. Add the **planner**
(`Agentic.run` / `TaskPlanner`) when the task list itself should come from
an LLM. Each layer is optional and composes with the ones below it.

## Extension System

Agentic includes a powerful Extension System to help integrate with external systems and customize the framework's behavior. The Extension System consists of three main components:

### Domain Adapters

Domain Adapters let you customize Agentic's behavior for specific domains like healthcare, finance, or legal:

```ruby
# Create a domain adapter for healthcare
adapter = Agentic::Extension.domain_adapter("healthcare")

# Add domain-specific knowledge
adapter.add_knowledge(:terminology, {
  terms: ["patient", "diagnosis", "treatment"],
  specialty: "cardiology"
})

# Create a custom prompt adapter
prompt_adapter = ->(prompt, context) {
  specialty = context[:domain_knowledge][:terminology][:specialty]
  "#{prompt} [Adapted for #{context[:domain]} #{specialty}]"
}

# Register the adapter
adapter.register_adapter(:prompt, prompt_adapter)

# Apply adaptation to a prompt
adapted_prompt = adapter.adapt(:prompt, "Describe the symptoms")
# => "Describe the symptoms [Adapted for healthcare cardiology]"
```

### Protocol Handlers

Protocol Handlers standardize connections to external systems and APIs:

```ruby
# Get the protocol handler
handler = Agentic::Extension.protocol_handler(
  default_headers: { "User-Agent" => "AgenticApp/1.0" }
)

# Create and register a protocol implementation
http_protocol = Object.new
def http_protocol.send_request(endpoint, options)
  # Implement HTTP request logic
  { status: 200, body: "Response data" }
end

# Register the protocol
handler.register_protocol(:http, http_protocol, { timeout: 30 })

# Send a request
response = handler.send_request(:http, "/api/data", {
  method: "GET",
  headers: { "Accept" => "application/json" }
})
```

### Plugin Manager

The Plugin Manager handles third-party extensions and their lifecycle:

```ruby
# Get the plugin manager
manager = Agentic::Extension.plugin_manager

# A plugin is any object with #initialize_plugin and #call
class GreeterPlugin
  def initialize_plugin(context = {}) = true
  def call(name) = "hello, #{name}"
end

# Register a plugin (register! replaces an existing registration)
manager.register!("greeter", GreeterPlugin.new, { version: "1.0.0" })

# Get and use a plugin
if (plugin = manager.get("greeter"))
  result = plugin.call("agentic")
end

# Disable a plugin
manager.disable("greeter")
```

## Agent Specification and Task Definition

Agentic provides structured representations for agents and tasks through several key value objects:

### Agent Specification

The AgentSpecification defines the requirements for an agent:

```ruby
# Create an agent specification
agent_spec = Agentic::AgentSpecification.new(
  name: "ResearchAgent",
  description: "An agent that performs research",
  instructions: "Research the given topic thoroughly"
)

# Convert to a hash representation
hash = agent_spec.to_h

# Create from a hash representation
agent_spec_from_hash = Agentic::AgentSpecification.from_hash(hash)
```

### Task Definition

The TaskDefinition defines a task to be performed by an agent:

```ruby
agent_spec = Agentic::AgentSpecification.new(
  name: "ResearchAgent", description: "Researches topics", instructions: "Research thoroughly"
)

# Create a task definition
task_def = Agentic::TaskDefinition.new(
  description: "Research AI trends",
  agent: agent_spec
)

# Convert to a hash representation
hash = task_def.to_h

# Create from a hash representation
task_def_from_hash = Agentic::TaskDefinition.from_hash(hash)
```

### Execution Plan

The ExecutionPlan represents a plan with tasks and expected answer format:

```ruby
agent_spec = Agentic::AgentSpecification.new(
  name: "ResearchAgent", description: "Researches topics", instructions: "Research thoroughly"
)
task_def = Agentic::TaskDefinition.new(description: "Research AI trends", agent: agent_spec)

# Create an expected answer format
expected_answer = Agentic::ExpectedAnswerFormat.new(
  format: "PDF",
  sections: ["Summary", "Trends", "Conclusion"],
  length: "10 pages"
)

# Create an execution plan
plan = Agentic::ExecutionPlan.new([task_def], expected_answer)

# Convert to a formatted string
puts plan.to_s

# Convert to a hash representation
hash = plan.to_h
```

### Agent Configuration

The AgentConfig provides a configuration object for agents:

```ruby
# Create an agent configuration
config = Agentic::AgentConfig.new(
  name: "ResearchAgent",
  role: "Research Assistant",
  backstory: "You are an expert researcher with decades of experience",
  tools: ["web_search", "document_processor"],
  llm_config: Agentic::LlmConfig.new(model: "gpt-6-luna")
)

# Access configuration properties
puts config.name
puts config.role

# Convert to a hash representation
hash = config.to_h
```

## Agent Capabilities System

Agentic features a powerful Capability System that enables dynamic agent composition, self-assembly, and persistence. The system allows agents to be constructed with precisely the capabilities they need for specific tasks, and to be stored for future reuse.

### Capability Registry

The capability registry manages capability specifications and providers:

```ruby
# Define a capability specification
text_gen_capability = Agentic::CapabilitySpecification.new(
  name: "text_generation",
  description: "Generates text based on a prompt",
  version: "1.0.0",
  inputs: {
    prompt: { type: "string", required: true, description: "The prompt to generate text from" }
  },
  outputs: {
    response: { type: "string", description: "The generated text" }
  }
)

# Create a provider for the capability
text_gen_provider = Agentic::CapabilityProvider.new(
  capability: text_gen_capability,
  implementation: ->(inputs) { { response: "Generated text for: #{inputs[:prompt]}" } }
)

# Register the capability with the system
Agentic.register_capability(text_gen_capability, text_gen_provider)
```

The gem's standard capabilities (`text_generation`, `web_search`,
`data_analysis`, ... at 1.0.0) are defaults: your registration of a name
and version one of them holds replaces it, before or after assembly
starts, and gets its own content hash, so it is a new composition and
inherits none of the default's evidence. Content you registered yourself
is never replaced: registering different content under the same name and
version raises `Agentic::Errors::CapabilityConflictError`; register the
change as a new version. `Agentic.reset_assembly!` empties the registry
(for test suites).

A capability's **content hash** is part of every composition's identity,
so changed code never inherits old evidence. It covers the specification,
its rules' code, and what the implementation is (`Agentic::ContentIdentity`):
the bytes of every file of yours that defines it (a lambda's file, or the
files defining a class's methods, its mixins', superclasses' and singleton
methods), where in them each definition sits, and, followed with no
depth limit, the files that define the constants they name (a lambda that
calls `Service.call`, or looks a handler up in a table of classes, hashes
those files) and the top-level methods they call with parentheses. The
plain-data constants in the implementation's own file count by value too
(`PROMPT = File.read("prompt.txt")`), an Array or Hash only when frozen.
A composed, curried or `&:name` Proc is refused: nothing says what it does. Code in an installed gem is named
by the gem's name and version, so an upgrade gives a new identity. A gem
loaded with `path:` or `git:`, and your own project's `gemspec`, count as
your code: their files are read. agentic's own code is named by its
version, plus a digest of its files when it runs from a checkout. Core and
the standard library are left out. A composed capability's hash covers its
`compose_fn` and its parts' hashes. File bytes, not compiled code, so the
hash is the same on Ruby 3.3 to 4.1, unless your code names a library whose
gem version differs between them (`csv`, `json`). It is over-sensitive by
design: any edit to such a file gives a new identity, a re-proof rather
than inherited evidence. **What it can't see:** values a closure captured (registration warns, naming
them: a changed value needs a new version),
instance variables and other runtime state, a value computed when another file
loaded, what a constant not yet loaded names in its turn (load your code
before registering, in a trial as in production), names built at run time (`const_get("S" + x)`, `send`), top-level methods
called without parentheses, methods of objects passed in, monkey patches to classes your files don't name, and
code with no source file (eval'd code falls back to compiled instructions,
which change with the Ruby version). It reads the files when the capability
is registered, so a file rewritten in place before a lazy registration is
read as rewritten. Two definitions on one line share an identity. When such a part's behaviour changes, give it a new version.

### Agent Assembly Engine

The assembly engine dynamically constructs agents based on task requirements:

```ruby
# Define a task
task = Agentic::Task.new(
  description: "Generate a report on AI trends",
  agent_spec: Agentic::AgentSpecification.new(
    name: "Report Generator",
    description: "An agent that generates reports",
    instructions: "Generate a comprehensive report on the topic"
  ),
  input: {
    topic: "AI trends in 2023",
    format: "markdown"
  }
)

# Assemble an agent for the task
agent = Agentic.assemble_agent(task)

# The agent will automatically have capabilities like "text_generation"
# based on the task requirements
```

### Agent Persistence

Agents can be stored and retrieved for future use:

<!-- doctest: illustrative (requires an assembled agent, i.e. LLM credentials) -->
```ruby
# Store an agent for future use
agent_id = Agentic.agent_store.store(agent, name: "report_generator")

# Later, retrieve the agent by name
stored_agent = Agentic.agent_store.build_agent("report_generator")

# Or retrieve by ID
stored_agent = Agentic.agent_store.build_agent(agent_id)

# List all stored agents
agents = Agentic.agent_store.all
```

### Capability Composition

Capabilities can be composed into higher-level capabilities:

```ruby
registry = Agentic::AgentCapabilityRegistry.instance

# Register the two base capabilities. A name and version is never reused
# for other content, so these have names of their own: registering a
# different text_generation 1.0.0 after the one above would raise
# Agentic::Errors::CapabilityConflictError
[["report_writing", ->(i) { {response: "report on: #{i[:prompt]}"} }],
 ["sales_analysis", ->(i) { {summary: "avg sales #{i[:data][:sales].sum / i[:data][:sales].size}"} }]].each do |name, impl|
  spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
  Agentic.register_capability(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: impl))
end

# Compose multiple capabilities into a new one
registry.compose(
  "comprehensive_report",
  "Generates a comprehensive report with research and formatting",
  "1.0.0",
  [
    { name: "report_writing", version: "1.0.0" },
    { name: "sales_analysis", version: "1.0.0" }
  ],
  ->(providers, inputs) {
    analysis = providers[1].execute(data: inputs[:data])
    report = providers[0].execute(prompt: "Generate a report on: #{analysis[:summary]}")
    { report: report[:response], analysis: analysis }
  }
)

# Use the composed capability like any other
provider = registry.get_provider("comprehensive_report")
result = provider.execute(data: { sales: [120, 90, 143] })
```

## How agentic learns from its runs

Every run is a hypothesis about which parts do the job. Agentic records
what each task ran with, scores it, and shows you what
survived (ADR-025).

1. **Seed.** Give a goal, and optionally the models you are willing to try:

   ```bash
   export AGENTIC_CANDIDATE_MODELS=gpt-6-luna,claude-haiku-4-5
   ```

   or `Agentic.configure { |c| c.candidate_models = ["gpt-6-luna", {model: "claude-haiku-4-5", provider: "anthropic"}] }`.
   The run's own model (`--model`, `model:`) is always the default.
2. **Run.** Agents are assembled by default (`AssemblingAgentProvider`). For
   each task, the planner names capabilities from the registry, and
   `EvidenceCompositionStrategy` picks a *composition*: capabilities with
   versions, plus a model and provider. The agent's LLM client uses that model.

   <!-- doctest: illustrative (requires LLM credentials) -->
   ```ruby
   Agentic.run("Summarize the release notes", journal: "release.jsonl")
   ```

   ```bash
   agentic execute --plan plan.json --journal release.jsonl
   ```

3. **Journal.** Each task gets an `agent_built` line saying what it ran
   with and why:

   ```json
   {"event":"agent_built","task_id":"…","signature":"summarizer:summarize+text_generation",
    "composition_id":"5c0f3e8a91d2","composition":{"capabilities":[…],"model":"gpt-6-luna","provider":null},
    "chosen_by":"default","reason":"no evidence for summarizer:summarize+text_generation; default selection"}
   ```

   The composition is everything that affected the run: each capability's
   name, version, content hash (its spec plus its implementation's code) and
   mount, a hash of the instructions (what the agent is told about its
   role, purpose and instructions), the settings (`max_tokens`,
   `temperature`, protocol, provider options such as reasoning), the
   requested model and the provider's host (`"unknown"` when it can't be
   resolved before the run: a value of its own, never a wildcard). If a chosen part fails to attach, the line records what
   attached, plus `parts_mismatch: true` and what was `requested`.

   Every line has a stable `id`, so a line written twice is read once.
   `task_succeeded` and `task_failed` carry the `model` that answered, the
   `cost` in USD when RubyLLM can price it (an unknown cost is left out,
   never written as 0), `completed`, `truncated` and `finish_reason`, and
   `llm_attempts`: every HTTP attempt with its outcome and cost.
   `RetryHandler` is the one retry layer: RubyLLM's own retries are off,
   and `PlanOrchestrator` doesn't retry a failure `RetryHandler` gave up
   on, so a persistent 429 or 5xx costs at most 4 HTTP attempts per task
   (about 7 s of backoff, or as long as a 429's `Retry-After` asks, capped
   at 60 s a wait). Authentication, invalid-request, refusal and
   parse errors are never retried.
4. **Ledger.** When a journaled run finishes, the journal is folded into the
   ledger (`ledger.json` next to the agent store, by default
   `~/.agentic/ledger.json`). The ledger keeps **records, not tallies**: one
   trial per attempt (a retry is a new trial, so a failure before a success
   is kept), keyed by the attempt's id, plus verdicts. Totals per
   composition are computed from the trials when read, grouped under the
   task's *signature* (its role plus its requirement names), which is only
   a label. Folding the same journal again changes nothing, and a later
   fold may change only a trial's verdict (`passed`, `failed`,
   `verdict_source`); one that would change anything else under a recorded
   attempt id is kept in `ledger.conflicts` and the trial stays as it was.
   A trial is charged to the composition its journal recorded, its id
   recomputed; an attempt whose agent build failed is charged to none.

   **Completing a task is never success.** Each trial keeps `completed`,
   `passed`, `failed`, `truncated`, `errored` and `declined` apart
   (`Agentic::Outcome` is the one rule, shared by the journal, its replay,
   the ledger and the trial runner). A whole answer counts as a success
   only when a verdict source says it passed: a trial judge, assertions, or
   an evaluation report. An answer nothing judged is **unjudged** and moves
   no score. **Only an attempt the model answered can fail.**
   Without an answer there is nothing to judge, so a rejected request (400,
   404 for a retired model, 422), a rate limit, an outage, a pause for a
   person, a full disk or an exception on the way is **errored**: counted
   apart, moving no score, in ordinary runs and trials alike. Three in a
   row open the health breaker (below), so an approved composition whose
   model was retired gives way to the default. What the model's own reply
   did is a failure: a refusal or content-filter stop, an unparseable
   reply, used-up tool rounds, or a reply (or tool call) cut off by the
   output limit; output limits, `tool_rounds` and `tool_calls` are part of
   the composition. The live run fails a
   truncated or filtered reply, so its dependents never consume it; replay
   doesn't treat it as completed,
   so `--resume` runs it again. A later fold that carries an evaluation
   re-scores the trials it judges.

   The score is `(successes + 1) / (runs + 2)`, so an untried composition
   scores 0.5. **Only an approved verdict promotes**: a valid, unexpired
   `Agentic::Verdict` that says `promote`, by a listed judge, that a person
   approved (see [verdicts](#verdicts-and-plans)). A tally of runs never
   does.
5. **Second run.** Until ADR-027's E7 passes, **only a person changes what
   runs**. The strategy picks the composition a person approved, while the
   approval is in force, the composition is still a candidate on the model
   and host it was proved on, and its health breaker is closed. Otherwise it
   picks the default. Scores, failures and unapproved verdicts change
   nothing; the journal names them in the pick's reason:
   `"chosen_by":"default","reason":"9b7d2a6c4e10 scores 0.90 (8/8); running the default 5c0f3e8a91d2 (0/1, scores 0.33)"`.
   Candidate models and other capability versions are what evidence is shown
   for and what you can approve; none runs by itself.

   **A health breaker** opens on a composition whose latest attempts all
   errored, 3 or more in a row of any type (`breaker_threshold`,
   `AGENTIC_BREAKER_THRESHOLD`). An approved composition then gives way to
   the default; on the default itself it is an alert. It closes on any other
   outcome, 15 minutes after the last error (`breaker_cooldown`,
   `AGENTIC_BREAKER_COOLDOWN`, in seconds), when the approved composition is
   tried again and one more error reopens it, or when a person runs
   `agentic ledger reset-breaker SIGNATURE COMPOSITION_ID`. A pause for a
   person doesn't count. The `agent_built` line lists open breakers under
   `breaker_open`.

   There is no randomness, so the same ledger always gives the same pick. A
   stored agent that matches the task is reused (`chosen_by: "store"`) only
   when its parts are the ones the strategy would pick, and only while the
   ledger has no evidence for its signature.

A capability's name and version are never reused: registering different
content under a name and version you already registered raises
`Errors::CapabilityConflictError`. Register a change as a new version. (A
standard capability is a default your registration replaces; see
[Capability Registry](#capability-registry).)

Inspect and reset the evidence:

```bash
agentic ledger show                      # every signature: totals from trials, unjudged runs, verdicts
agentic ledger show --signature 'summarizer:summarize+text_generation'
agentic ledger fold old-run.jsonl        # record journals' attempts by hand (each counts once)
agentic ledger forget 'summarizer:summarize+text_generation'
agentic ledger approve SIGNATURE COMPOSITION_ID --by Ada   # approve a recommended composition
agentic ledger approvals                 # approvals, and whether each is still in force
agentic ledger reset                     # asks first; --yes to skip
```

The journal, the ledger and the agent store are authoritative records the
agent must not reach: a run given `--workspace` refuses to start when any
of them resolves inside the workspace (symlinks followed), since an
artifact could overwrite it. `Agentic::OutsideRecords.check!(workspace,
"ledger" => path, ...)` is the same check for your own runs.

The ledger is plain JSON you can read or audit. A `ledger.json` written
before 0.6 is kept as legacy, unjudged evidence: shown as such, never
counted. The first write over it copies the old file, as it was, to
`ledger.json.v1`; to go back to 0.5, move that copy back (0.5 can't read
the new format and calls it damaged; don't reset it from 0.5, which would
erase the kept evidence). `agentic ledger reset` clears the legacy
evidence too, and says so first. Turn learning off with
`AGENTIC_LEDGER=off`, `ledger: false` or `--no-ledger` (assemble, but don't
read or fold evidence), or turn assembly off entirely with `assembly: false`
or `--no-assembly` (plain LLM agents, as before 0.5).

Runs teach the ledger only when something judges them. On the default
path nothing does: completed runs are unjudged and errors move no score,
so **scores can't rise without a verdict source**, and the log,
`agentic execute`, `ledger fold` and `ledger show` say so. Fold with a
`RubyLLM::Evaluation::Report` whose cases name task ids (in their metadata
`task_id`, or as the case name):
`ledger.fold(ExecutionJournal.replay(path: "release.jsonl"), evaluation: report)`,
or run a trial with `--fold` (its judge is the verdict source).

### Verdicts and plans

A verdict (`Agentic::Verdict`) is a dated judgement on a planned
comparison, kept apart from the totals. It records the plan it was decided
under, the judge's identity and version, the full model identity, the
trials it rests on, an outcome (`promote`, `reject` or `inconclusive`), a
validity limit with an expiry, and a `valid` flag.

* **Invalid means inconclusive, never reject.** Truncation, provider
  errors, a condition at a ceiling or floor in the direction it blocks, or
  a verdict that doesn't rest on the ledger's own evidence make it invalid.
  What the test alone said is kept as `statistics["test_outcome"]`.
* **Expired means unknown**, not failed. Every verdict needs
  `validity["expires_at"]`; it holds until then. There is no use count.
* **Only a listed judge counts.** The judge is an outside item: list the
  judges whose verdicts count in configuration, `c.judges = [...]`. An
  entry pins one judge by at least its `version`, `assertions_sha256`,
  `scorers` and `model` (which may be nil); a looser entry is refused.
  `agentic trial` prints the entry to paste, and says when the judge isn't
  listed. A verdict by any other judge is recorded but never counted: it
  neither recommends nor revokes. Nothing is listed by default.
* **A careless plan proves nothing.** `c.proof_limits` sets the loosest plan
  a counted verdict may rest on: `max_alpha` 0.05, `min_gain` 0.05,
  `min_tasks` 30, `max_errors` 0.05, `max_truncation` 0,
  `max_validity_days` 180, `allow_underpowered` false and `rules`
  `["default"]`. A verdict beyond
  them is recorded invalid, and `agentic trial` says so before it spends
  anything. `c.proof_limits = {min_tasks: 71}` changes one.
* **A missing trial can't make a verdict.** A trial that errors gives no
  answer, and neither does one whose request the provider rejected: only a
  trial where the model gave a usable reply can be won or lost, so a
  version whose model was retired can't be beaten, only reported (an
  `ALERT`, and the summary's `alerts`). The test runs again with every missing trial against the outcome
  (for a promote, the candidate's as fails and the current version's as
  passes), and a verdict that doesn't survive that is invalid.
* **Only scheduled trials are judged.** `trial --fold` registers its run in
  the ledger before it starts: the plan, and each trial's composition and
  task. The judge's verdict counts only for those, and only until the run
  closes, whatever files turn up beside the journals later. A scored trial
  that isn't one of them is **set aside**: `ledger show` lists it with the
  reason and the judge's result, and it moves no score.
* **A verdict is derived, not asserted.** `record_verdict` recomputes the
  outcome from the trials it cites under its plan's decision rule (with
  the plan's seed) and records the verdict invalid when the two differ,
  when the trials fall short of the plan's sample (`verdict_trials`), when
  it names no current composition, or when its trials weren't scheduled
  under its plan. The ledger assigns every verdict's id and
  date, so no verdict overwrites another.
* **A verdict only recommends; a person approves.** Until E8 and E7
  pass (ADR-027 Phase 2), no verdict changes the running composition by
  itself. A valid, unexpired promote is a *recommendation*: `ledger show`
  and the journal's selection reason name it, "not approved". Approve it
  with `agentic ledger approve SIGNATURE COMPOSITION_ID [--by NAME]`
  (`ledger.approve(signature, id, by:)`); the approval cites that verdict,
  and `agentic ledger approvals` lists approvals and whether each is still
  in force. An approval holds until its verdict expires, a later valid
  reject or inconclusive on the same candidate ends it, or you approve
  something else, which replaces it. The approved composition runs for
  tasks in the verdict's slot, while its parts, instructions, settings,
  tools, model and host are what was proved; otherwise the default runs.
  A candidate with content blocks or instruction fragments can't be
  approved: assembly has no place for them.
* **An edited ledger can't make a promotion.** The ledger checks a verdict
  against the journals its trials came from, when it records it and again
  when you approve it: the results, the compositions, the tasks, the plan
  and the judge. So keep a run's directory until you have approved its
  verdict; if a journal is gone, the approval is refused and says which. An
  edit to the ledger and the journals alike isn't caught, nor an approval
  written into the file by hand.
* **What a trial proves, and what it doesn't.** It proves the composition
  on the suite's inputs, sent as written. A live task wraps its input in
  agentic's task template (`Task#build_prompt`), which isn't part of the
  identity: write the suite's inputs the way your tasks read. The tools in
  `c.tools` are part of the identity, and a trial offers none of them, so a
  run that has any is another composition.
* **The slot** is the task's role and requirement names, which always
  include `text_generation`. The runner prints the one its evidence goes
  to; set the matrix's `slot` when the capabilities don't give it.
* **The latest valid verdict per candidate decides.** A later reject or
  inconclusive revokes an earlier promote. An invalid verdict decides
  nothing.
* **A change of host, judge or model needs a new verdict.** The host is
  part of every composition's identity, so a candidate whose requests go
  elsewhere is a new composition, and so is one whose code, a gem it uses
  or agentic changed version. Only verdicts by a listed judge count: take
  a judge off the list and its verdicts must be proved again. A verdict is
  used only when the model identity it names for the candidate is the one
  the candidate runs on: the requested model, provider and host (an
  unknown host matches only an unknown host), the agentic and RubyLLM
  versions, and the model its latest trial reported. The use is the slot:
  a verdict holds for its signature only.
* **Trials and runtime share one identity.** The trial runner and
  runtime assembly build a composition the same way (the instructions as
  the agent is told them, the settings, the host), so a trial condition
  with the same role, purpose (the matrix base's `purpose`), instructions,
  capabilities, model and settings as a task's agent has its id, and its
  verdict reaches selection. A condition with instruction fragments or
  content blocks has parts no runtime agent has.
* `ledger.record_verdict(verdict)` sets `decided_at` itself and records
  the verdict invalid unless it cites at least one trial, every cited
  trial is in the ledger, ran the verdict's current or candidate
  composition, is from the verdict's slot and was judged, and at least one
  ran the candidate, and it names its judge and the candidate's model
  identity. Its plan must be one the ledger stored
  (`ledger.record_plan(plan)`) before the first of those trials, by the
  ledger's own clock (when it received the plan and each trial), with the
  same hash and date.

A plan (`Agentic::AnalysisPlan`) is written and hashed before any evidence:
the comparison, the minimum gain, the decision rule, the sample size and
the stopping rule. The trial runner writes it as `plan.json` and, with
`--fold`, stores it in the ledger before the first trial. A plan file is
only as good as the hash it is checked against:
`AnalysisPlan.read(path, expected_sha256:)` refuses one that doesn't match
the hash it was recorded under (a manifest's, a verdict's or the ledger's),
since anyone who edits a plan can rewrite its own hash too.

## Running trials

`agentic trial` measures what a change does before anyone relies on it
(ADR-026). It runs a task suite under a matrix of conditions, judges each
run in a separate process, and reports effects with their uncertainty.

```bash
agentic trial suite.yml --matrix matrix.yml --repetitions 3 --budget 2.00 --dry-run
agentic trial suite.yml --matrix matrix.yml --repetitions 3 --budget 2.00 --seed 42
```

A **suite** lists tasks and how each is judged. Assertions (`contains`,
`not_contains`, `equals`, `matches`) and scorer commands never reach the
candidate. `held_out: true` keeps a task for confirmation.

```yaml
name: arithmetic
version: "1"
estimated_cost_per_run: 0.002      # USD; an unpriced run counts at this, never as 0
judge: {version: "1", error_rate: 0.02}
tasks:
  - {id: add, input: "What is 2 + 2? Reply with the number.", assertions: [{type: contains, value: "4"}]}
  - {id: hard, input: "…", scorer: score.rb, held_out: true}
```

A scorer reads `{"task_id", "input", "output"}` as JSON on stdin. It
passes with exit status 0 and fails with 1, or writes
`{"passed": true|false, "detail": …}` to the file `AGENTIC_VERDICT_FILE`
names. What it prints is never a verdict, since that is often the
candidate's own text. It runs in an empty scratch directory with a bare
environment, so it has no keys and no git history, and its SHA-256 is
taken at the start: a scorer edited mid-trial scores nothing.

Tasks made from the same thing (a repository, a document, a template) tend
to pass and fail together. Give each task a `source` and the statistics
treat a source as one observation, in the intervals and the significance
test: with five tasks to a source, ignoring it can find a difference
between two equal versions up to 25% of the time instead of 5%. A suite
names every task's source or none, takes at most five tasks from one
(`max_tasks_per_source`), and keeps a source on one side of `held_out`.

A **matrix** names factors and their levels. The first level is the
reference. A level can add instruction fragments, mount a content block at
`instructions`, `input` or `tool` (offered as `read_<block>`), add
capabilities, or switch `{name, provider, settings}` for the model. The
decision rule is declared here, before the run:

```yaml
name: placement
base: {role: a careful assistant, instructions: Answer the question., model: gpt-6-luna, provider: openai,
       settings: {max_tokens: 2000}}
blocks:
  index: {version: "1", content: "…the docs index…"}
factors:
  - name: placement
    levels:
      - {name: none}
      - {name: instructions, blocks: [{block: index, mount: instructions}]}
      - {name: tool, blocks: [{block: index, mount: tool}]}
design: {type: full}               # full, fractional (design.generators), leave_one_out, verdict; design.dominant
effect_of_interest: 0.12           # or {main: 0.12, interaction: 0.15}
baseline_pass_rate: 0.5
decision: {min_gain: 0.10, alpha: 0.05}
validity: {days: 90, scope: these models, this suite}
```

Before any run, the trial:

1. **Prints its power.** That's the smallest detectable main effect and
   pairwise interaction, at 80% power and a two-sided 5% test. For a
   verdict, it also prints the tasks needed, as `7.85 × s² / gain² × 1.33`.
   A design that can't detect the declared effect is refused unless you
   pass `--underpowered`, which is recorded.
2. **Builds every condition's request without sending it**, and hashes it.
   If two conditions produce identical requests, the difference between
   them never reaches the model, so the design is refused (#160). That's
   the case for two capability versions on the default path. `--dry-run`
   stops here.
3. **Writes `plan.json`** (the hashed analysis plan) and **`manifest.json`**:
   the run id, design, seed, power, decision rule, judge and starting
   commit. Nothing is summarized until the schedule ends.

Then it runs the schedule in a seeded random order. A verdict interleaves
both versions per task. Each trial gets a journal,
`trials/<run id>-tNNNNN.jsonl` (trial ids carry the run's id, so two runs
can share a ledger), holding:

* the factor levels;
* each part's version, mount point, and whether it was seen and opened;
* the request hashes and raw requests;
* the model: requested, reported, provider, host and settings;
* the judge;
* tokens and cost;
* `completed`, `passed` and `failed`, recorded separately (completing a
  task is never a pass);
* `finish_reason`, and `truncated` when the reply stopped at the output
  limit. A truncated reply isn't complete and isn't scored. If a
  condition's truncation rate exceeds the matrix's `max_truncation`
  (default 0), its verdict is marked `"valid": false`, because it would
  measure the limit rather than the change. Output limits and reasoning
  settings are part of what a verdict is valid for. A truncated reply is a
  failure, as the ledger counts it;
* `errored` when the model gave no usable reply, whatever the cause. Such a
  run, like one the judge couldn't score, is `missing`: left out of the pass
  rates, cited by the verdict and tested against its outcome, and if a condition's error rate exceeds the
  matrix's `max_errors` (default 0.05, written into the plan) its
  verdict is marked invalid, for the same reason as truncation;
* a validity limit (`validity.days`; a verdict holds until it expires);
* the raw output.

The trial stops starting runs once the journaled cost reaches `--budget`.

`summary.json` reports:

* per condition, the pass rate with a bootstrap interval that resamples
  tasks;
* main effects and pairwise interactions, in points and log-odds;
* leave-one-assembly-out error for additive, pairwise and dominant-part-only
  models;
* per condition, whether its pass rate sits at a `ceiling` (above the
  matrix's `ceiling`, default 0.9) or a `floor` (below `floor`, default
  0.1). A bound marks a verdict invalid only in the direction it makes
  impossible (#168): both conditions at the same bound invalidate any
  outcome; the current condition at the ceiling invalidates a promote, or
  a reject for falling short of `min_gain`, but not a reject for
  significant harm; the current condition at the floor invalidates a
  reject for harm, but not a promote. The candidate's bound alone blocks
  nothing;
* for a verdict, whether the ledger checked it (`checked_by`: with
  `--fold`, the ledger's own verdict; without, only the test's result,
  which approves nothing), the per-task difference with its SE, a sign-flip
  permutation test (exact McNemar at one run per task), the task-difficulty
  correlation, and the outcome: `promote`, `reject` or `inconclusive`. An
  invalid verdict is always `inconclusive`, and an interval of zero width
  never rejects.

A verdict design also writes `verdict.json`, pointing to its plan.

**Sizing a verdict.** There is no universal number of tasks. Size it from a
pilot on the provider and kind of task in question, and declare the
pilot's `difference_sd` in the matrix. Without one, the runner uses the
no-pilot planning value s = 0.39 (about 160 tasks for a 10-point verdict)
and says so. On the same suite, gpt-4o-mini needed about 71 tasks for 10
points, and a model at the ceiling can't be sized at all (experiments 001
and 002).

If the suite has held-out tasks, the summary reports them separately, and
only their verdict is the confirmation. Effects hold for that composition
set, those models and that suite, not as fixed properties of a part.

Trials never touch the composition ledger unless you pass `--fold`. Even
then, only a judged pass counts as a success, and a verdict design's
verdict is recorded with its trials. `Agentic::Trials.run(suite:,
matrix:, ...)` is the same thing from Ruby. `Agentic::Trials::Replay` reads
a trial journal's recorded requests for step-by-step replay (#158). Sending
them to another model isn't built in yet: you pass a `step:` callable.

## Configuration

### Choosing a provider

Agentic sends every LLM call through [RubyLLM](https://rubyllm.com). The
provider is part of each `LlmConfig`; leave it out and RubyLLM picks it from
the model name using its model registry:

<!-- doctest: illustrative (constructing a client requires credentials) -->
```ruby
claude = Agentic::LlmConfig.new(model: "claude-sonnet-5-5", provider: :anthropic)
gemini = Agentic::LlmConfig.new(model: "gemini-2.5-flash") # provider resolved from the registry
local  = Agentic::LlmConfig.new(model: "llama3.2", provider: :ollama)

Agentic::TaskPlanner.new("Write a blog post", claude).plan
```

From the CLI, `agentic plan --model claude-sonnet-5-5 --provider anthropic "..."`.

### Credentials

Provider keys come from RubyLLM's configuration. Agentic's chats run in a
private copy of it, so whatever you set with `RubyLLM.configure` applies:

```ruby
RubyLLM.configure do |config|
  config.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]
  config.gemini_api_key = ENV["GEMINI_API_KEY"]
end
```

To set RubyLLM keys (or any other RubyLLM setting) for agentic only, without
touching the global configuration, use `ruby_llm`:

```ruby
Agentic.configure do |config|
  config.ruby_llm do |ruby_llm|
    ruby_llm.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]
    ruby_llm.request_timeout = 180
  end
end
```

`Agentic::LlmClient.new` fails fast with `Agentic::Errors::ConfigurationError`
when no provider has credentials.

#### OpenAI and OpenAI-compatible endpoints

The OpenAI key can also come from agentic's own settings, which are laid over
RubyLLM's OpenAI settings:

1. Environment variable:
   ```bash
   export OPENAI_ACCESS_TOKEN="your_api_key"   # or AGENTIC_API_TOKEN
   ```

2. In your Ruby code:
   ```ruby
   Agentic.configure do |config|
     config.access_token = "your_api_key"
   end
   ```

For another OpenAI-compatible host (OpenRouter, a proxy) or a local endpoint,
set `AGENTIC_API_BASE_URL` and, if the endpoint needs one, `AGENTIC_API_TOKEN`.
Behind a custom base URL, a config with no `provider:` means `:openai`, and
model names skip RubyLLM's registry (it won't know local model names).
`OPENAI_ACCESS_TOKEN` from the environment goes only to OpenAI or
`OPENAI_BASE_URL`, never to an `AGENTIC_API_BASE_URL` host or to a host you set
with `config.api_base_url =`, so an OpenAI key in your shell stays with OpenAI.
A token you assign with `config.access_token =` goes wherever you point it.

Keep the key out of `.agentic.yml`: that file holds non-secret settings such
as `model`, is written in plain text to your project directory, and is not read
for credentials. `agentic config set` refuses keys that look like secrets.

### LLM Configuration

You can customize the LLM behavior:

<!-- doctest: illustrative (constructing a client requires credentials) -->
```ruby
config = Agentic::LlmConfig.new(
  model: "gpt-6-luna",
  provider: :openai,  # optional; nil lets RubyLLM resolve it from the model
  max_tokens: 2000    # includes the tokens a reasoning model thinks with
)

# temperature, top_p and the penalties are sent only when set. OpenAI's
# reasoning models, gpt-6-luna included, don't support temperature or top_p
# unless reasoning effort is "none".
warmer = Agentic::LlmConfig.new(model: "claude-haiku-4-5", temperature: 0.7)

# Use in TaskPlanner
planner = Agentic::TaskPlanner.new("Write a blog post", config)

# Or with LlmClient directly
client = Agentic::LlmClient.new(config)
```

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake spec` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

### Running Tests

Agentic includes a comprehensive test suite with both unit tests and integration tests. To run all tests:

```bash
rake spec
```

To run specific test categories:

```bash
# Run just integration tests
rspec spec/integration/

# Run a specific integration test file
rspec spec/integration/plan_orchestrator_integration_spec.rb

# Run with verbose output
rspec spec/integration/ --format documentation
```

The integration tests cover real-world scenarios including:
- Complex orchestration patterns with dependencies
- Agent specification and task definition interactions
- Timeout and retry behaviors
- Error handling in complex scenarios

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version, update the version number in `version.rb`, and then run `bundle exec rake release`, which will create a git tag for the version, push git commits and the created tag, and push the `.gem` file to [rubygems.org](https://rubygems.org).

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/codenamev/agentic. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [code of conduct](https://github.com/codenamev/agentic/blob/main/CODE_OF_CONDUCT.md).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

## Code of Conduct

Everyone interacting in the Agentic project's codebases, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct](https://github.com/codenamev/agentic/blob/main/CODE_OF_CONDUCT.md).
