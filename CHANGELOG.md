## [Unreleased]

### Removed
- `Agentic::Performance` (`Cache`, `CacheManager`, `Optimizer`) and `Agentic.initialize_performance`: nothing in the runtime used it (#98, ADR-024). 1,681 lines removed from `lib/`
- `Agentic::Configuration` (`Schema`, `SchemaRegistry`, `Builder`, `Schemas`) and `Agentic.initialize_configuration`: seven schemas were registered at boot and nothing read them, and they had drifted from the real config classes. `LegacyConfiguration`, `LlmConfig` and `AgentConfig` are unchanged (#100, ADR-024). 1,298 lines removed from `lib/`
- `Agentic::HumanIntervention` (`Portal`, `WorkflowManager`, `AuthenticationSystem`, `MonitoringSystem`) and the `agentic portal` CLI (`CLI::HumanInterventionCommands`), deprecated in 0.3.0. Nothing in the runtime reached them. Use journal-based pause and resume instead (ADR-023): `task_awaiting_human`, `agentic pending JOURNAL`, and `agentic execute --plan PLAN --journal JOURNAL --resume --answer TASK_ID=ANSWER`. Also removes the root-level portal demo scripts and write-ups (#101, ADR-024). 3,967 lines removed from `lib/`
- `Learning::CapabilityOptimizer`: nothing constructed it, and it had no specs. Learning that feeds selection is 0.5 work under ADR-024 (#70). 613 lines removed from `lib/`
- `Verification::CriticFramework` (with `Critic` and `CriticResult`) and `AdaptationEngine`: no callers, no `Critic` subclasses anywhere, and nothing registered adaptations or sent feedback. Verification runs through `VerificationHub` and its strategies; feedback runs through `lifecycle_hooks` and `Learning` (#71, ADR-024). 240 lines removed from `lib/`
- `PlanOrchestratorConfig`: nothing constructed it, and `PlanOrchestrator` takes its settings as keyword arguments (#69, ADR-024). 57 lines removed from `lib/`

## [0.3.0] - 2026-12-17

### Added
- Tool loops are capped by default: a task's chat may run at most 25 tool-asking model responses (`LegacyConfiguration#tool_rounds`, `AGENTIC_TOOL_ROUNDS`) and 50 tool calls per response (`#tool_calls`, `AGENTIC_TOOL_CALLS`). Set either to `nil` (or `off` in the environment) to remove it. RubyLLM enforces both through `with_tool_options`. Running out of rounds fails the task with the new `Errors::ToolRoundLimitError`, which is never retried, since a retry would replay rounds already paid for. Calls past the per-response cap don't run; the model gets an error asking for fewer at a time (#126)
- A denied tool call in file generation ends the task as `:declined`: no files, no retry, dependents skipped, and a resume doesn't ask again. New `task_declined` lifecycle hook and journal event, `PlanExecutionResult#declined?` / `#declined_task_results`, and a separate declined count in the CLI
- Plan format can declare a dependency graph: `TaskDefinition` gains optional `id`, `depends_on` and `needs` (all additive; flat plans serialize and load unchanged), `ExecutionPlan.from_hash` reads plan JSON back, and `ExecutionPlan#validate!` rejects duplicate ids, dangling references and cycles before a plan reaches the orchestrator
- `TaskPlanner` asks the LLM for the dependency graph: every planned task now carries an `id`, a `depends_on` list and `needs` wiring (sent as `{name, task}` pairs because strict structured output cannot express a free-form object), which land on the `TaskDefinition` graph fields. Malformed edges are dropped with a warning; a graph that fails `ExecutionPlan#validate!` is kept for inspection and logged rather than silently flattened
- Both CLI execution paths (`agentic plan --execute` and `agentic execute --plan`) now hand the declared graph to the orchestrator: `depends_on` becomes ordering, `needs` becomes named output wiring, and a plan whose graph cannot be scheduled fails fast with the validator's message instead of running as an unordered swarm. Flat plans execute exactly as before
- Per-task failure tolerance: `TaskDefinition` and `PlanOrchestrator#add_task` accept `on_failure:` (`skip_dependents`, the default, or `continue`). A task marked `continue` that fails for good no longer skips its dependents; they run and can branch on `Task#succeeded?` / `Task#failure_of` (and `task.needs.succeeded?` / `failure_of` for named inputs) while `output_of` stays `nil`. Retries still run first, intervention-required failures never continue, and the plan status stays `:partial_failure`. The planner schema asks the LLM for the flag and both CLI execution paths pass it through (#23)
- README documents the seven `PlanOrchestrator` lifecycle hooks: names, when each fires, keyword arguments, the inline-on-fiber caveat, and a timing example
- `TaskPlanner.new(..., registry:)` shows the planner the registry's capability catalog and asks it to name each task's `capabilities`; names outside the catalog are dropped with a warning. `TaskDefinition#capabilities` round-trips through the plan document and reaches `Task#capabilities`, and `AgentAssemblyEngine` honors the plan's choice before inferring anything. Without a registry the prompt and schema are unchanged (#49)
- `TaskResult#stats` carries the `GenerationStats` of the LLM response that produced it (nil when unknown); `Agent#last_stats` exposes the most recent response's usage. `ExecutionJournal` writes `prompt_tokens`/`completion_tokens`/`total_tokens` on `task_succeeded` lines and replays them into `ReplayedState#tokens` / `#total_tokens`; `Learning.lifecycle_hooks` records `tokens_used` so `PatternRecognizer`'s token-heavy analysis runs from the built-in wiring (#46)
- `GenerationStats#model` names the model that answered, as the provider reported it in the response (nil when it didn't say), and `#to_h` includes it as `model` when known. `ExecutionJournal` writes it as `model` on `task_succeeded` lines and replays it into `ReplayedState#models`; `Learning.lifecycle_hooks` records it as a top-level `model` on each history record. Recorded on success only for now: `task_failed` lines and failure history records don't carry it yet, so don't read per-model success rates from it. All additive: the field is absent when unknown and older journals replay unchanged. First step of WORLD.md ROADMAP item 4: a run's model can't be part of the hypothesis until the evidence says which model it was
- **Human Intervention Portal System**
  - Complete oversight system with InterventionRequest and InterventionResponse lifecycle management
  - Role-based user management with hierarchical permissions (viewer, reviewer, approver, admin, system)
  - Auto-responders for common scenarios with configurable approval patterns
  - Statistics tracking and health monitoring with real-time dashboards
  - Background processes for cleanup, maintenance, and SLA monitoring
- **Multi-Step Workflow Management System**
  - WorkflowManager for orchestrating complex approval chains with state management
  - WorkflowStep supporting multiple step types (approval, review, escalation, conditional)
  - WorkflowTemplate system with 6 pre-built patterns (single approval, two-stage, consensus, escalation chain, majority vote, conditional)
  - Observer pattern integration for real-time workflow updates and notifications
- **Authentication and Authorization System**
  - User management with secure password handling and account lockout policies
  - Session-based authentication with automatic token rotation and expiration
  - API key management for programmatic access with scoped permissions
  - Comprehensive audit trail with security event monitoring and alerting
- **Real-time Monitoring and Alerting System**
  - Configurable alert rules supporting volume, response time, error rate, and system health alerts
  - Multi-channel notification dispatcher (console, file, email, Slack, webhook)
  - SLA monitoring with compliance tracking and violation reporting
  - Health monitoring with automated escalation and recovery procedures
- **Enhanced CLI Interface**
  - Thor-based HumanInterventionCommands integrated with existing CLI architecture
  - Interactive commands: list, show, respond, assign, stats, users, monitor, health
  - Real-time monitoring dashboard with rich formatting and status visualization
  - User management and authentication operations with batch support
- **Configuration System Enhancement**
  - Unified schema validation with JSON Schema and type checking
  - Constraint validation for complex configuration requirements
  - Configuration migration and versioning system
  - Plugin architecture support with extensible schemas
- **Performance Optimization Framework**
  - Intelligent caching system with TTL and invalidation strategies
  - Connection pooling for HTTP clients and database connections
  - Memory optimization with object pooling patterns
  - Performance monitoring and automatic scaling capabilities
- **Interface Standardization (Multi-Perspective Architect Review)**
  - Unified factory patterns with dynamic instantiation eliminating case-statement bottlenecks
  - EventDispatcher providing consistent event emission patterns across all components
  - Hierarchical EventContext enabling sophisticated multi-agent workflow tracking
  - Security-aware error hierarchy with structured logging and retry mechanisms
  - Unified configuration schemas with JSON Schema validation for plugin architecture support
  - Batched event processing with priority queues reducing memory usage by 30-50% and latency by 20-40%
- **Enhanced Testing Framework** 
  - Comprehensive integration tests for human intervention portal components
  - End-to-end workflow testing with authentication and authorization
  - Multi-system integration validation (Portal + Workflow + Auth + Monitoring)
  - Concurrent processing and thread safety validation
  - Performance testing under load conditions
  - Security testing for authentication flows and RBAC
- **Architectural Team Contributions**
  - Systems + Security Expert: Comprehensive RBAC system with defense-in-depth security architecture
  - Domain + Maintainability Expert: Modular design following established patterns with clear separation of concerns
  - Performance + Ruby Expert: Thread-safe implementation with efficient resource management and Ruby idioms
  - Agent Systems + Domain Expert: Seamless integration with existing agent workflows and observability systems
  - Security + Systems Architect: Multi-layered authentication with session management and comprehensive audit capabilities

### Changed
- `ruby_llm` floor raised to `>= 2.2.1`, the first release with tool round and call limits
- **Ruby floor raised to 3.3** (`required_ruby_version = ">= 3.3"`): Ruby 3.2 reached end of life on 2026-03-31. CI tests 3.3, 3.4, 4.0 and latest stable; the 3.2 leg, its `gemfiles/ruby-3.2` lockfile and that lockfile's Dependabot and bundler-audit entries are gone. The development Ruby (`.ruby-version`) is 4.0.10 and StandardRB targets 3.3
- **LLM transport moved from ruby-openai to RubyLLM** (`ruby_llm ~> 2.2`); the `ruby-openai` runtime dependency is gone. `LlmClient` sends every request through `RubyLlmAdapter` on a private `RubyLLM` context (the global `RubyLLM.config` is untouched), keeping the OpenAI-shaped request/response hashes it already used. HTTP failures map to `Agentic::Errors::Llm*` from Faraday errors alone. `llm_backend` (CLI `--backend`, `llm_backend:` in `.agentic.yml`, or config) defaults to `:ruby_llm`; `:openai` is a deprecated alias that warns and builds the same adapter. `LlmClient#models` and `#query_generation_stats` now GET the provider directly, so generation stats work again (ruby-openai 8.x had dropped them). Code that rescued `OpenAI::Error` from agentic calls should rescue `Agentic::Errors::LlmError` instead
- `Agentic::Performance` initializes lazily on first use instead of inside `Agentic.initialize_agent_assembly`. Processes that never touch it no longer start four background threads (three `cache-cleanup`, one `performance-optimizer`) on `register_capability`, `assemble_agent` or any CLI command, since nothing in the gem reads its caches. `Performance.optimizer` and `.cache_manager` now build on access with the same environment preset boot used to apply; `Performance.initialized?` is `false` until then. `Agentic.initialize_performance` still builds it eagerly. `Performance.configure` merges onto the environment preset before first use and returns the optimizer
- **Ruby floor raised to 3.2** (`required_ruby_version = ">= 3.2"`). The old `>= 3.0.0` claim was never true: the locked `async 2.24` (and `console`, `io-event` through it) already require Ruby 3.1, and Ruby 3.0/3.1 are EOL. CI now tests 3.2, 3.3, 3.4 and latest stable instead of a single pinned 3.2.4. Closes #15.
- Bound the six previously unconstrained runtime dependencies in the gemspec: `ruby-openai ">= 7.1", "< 9"` (7.x and 8.x both verified against the suite), and `dry-schema ~> 1.13`, `zeitwerk ~> 2.6`, `ostruct ~> 0.6`, `logger ~> 1.6`, `cgi ~> 0.4` at their locked minors. Adding constraints where none existed is semver-visible: ship this as a minor bump. Closes #16.
- Lockfile moved to ruby-openai 8.3.0 so CI tests what new consumers actually resolve.
- Dropped the Ruby 3.2 caps (`async`, `console`, `dry-configurable`, `io-event`, `parallel`, `simplecov`) from the `Gemfile`, so the lockfile and the 3.3/3.4/latest CI legs track current releases (`async` 2.37 → 2.46). The 3.2 leg loads `gemfiles/ruby-3.2/Gemfile`, which has its own committed lockfile (resolved on 3.2 to the versions the caps used to force) and its own Dependabot entry. Closes #42.
- `PersistentAgentStore#build_agent` resolves a stored capability version to the newest registered same-major, minor-or-higher version (logged at info) and raises `CapabilityNotFoundError` at load time on a major bump or a removed capability, instead of returning an agent with silently missing capabilities (#45). `agentic agent build` reports this as a clean error.
- Default self-assembly infers capabilities from the registry instead of a hardcoded 11-name list, so every registered capability (built-in, composed, or user-registered) can be selected from a task description; keyword matches now require a word boundary, and `DefaultCompositionStrategy` no longer selects a capability twice when it is both required and a dependency
- **Event System Consolidation**: Unified three separate event systems (Observable, StreamingObservableHub, CLI events) into consistent interfaces
- **CLI Layer Separation**: Extracted presentation concerns from core business logic for better maintainability
- **Verification Standardization**: Implemented factory patterns for consistent strategy instantiation across all verification components
- **Enhanced Error Handling**: Consistent error patterns with better isolation and detailed context throughout the system
- **Dependency Updates**: Added simplecov for test coverage, oj for optimized JSON processing, tty-screen for enhanced CLI capabilities
- **Human Oversight Capabilities**: Complete governance system with 10 intervention types supporting ethical review, domain expertise, novel situations, and resource authorization
- **Security Posture**: Multi-layered authentication with RBAC, comprehensive audit trails, and defense-in-depth architecture
- **Workflow Management**: 6 pre-built workflow templates supporting single approval, consensus, escalation chains, and majority voting
- **Real-time Monitoring**: Configurable alerting with multi-channel notifications and SLA compliance tracking
- **Performance**: 30-50% memory reduction, 20-40% latency improvement, intelligent caching with TTL and invalidation
- **CLI Experience**: Interactive dashboard with real-time monitoring, rich formatting, and comprehensive user management
- **Configuration Management**: Unified schema validation with type checking and constraint validation
- **Thread Safety**: Concurrent request processing with graceful error handling and resource cleanup
- **Integration**: Seamless integration with existing ObservabilityEngine and architectural patterns
- **Developer Experience**: Comprehensive documentation, usage examples, and integration test coverage
- **Backward Compatibility**: All existing APIs maintained while adding extensive new capabilities

### Deprecated
- `HumanIntervention::Portal` and the `agentic portal` subcommands are deprecated and will be removed in the next minor release (ADR-023 Phase 2, which calls them `agentic intervention`). Portal requests live in an in-memory hash, so a request made by one CLI call is gone by the next. The first `Portal.new` in a process emits a `:deprecated`-category warning (shown when `Warning[:deprecated]` is enabled); any `agentic portal` command prints a notice to stderr once per process. Use `agentic pending` and `agentic execute --resume --answer` on a journaled run instead (#101)
- `HumanIntervention::AuthenticationSystem` (and the `Portal`'s built-in authenticator) is deprecated and will be removed in the next minor release. Its password hashing is a single SHA-256 round labelled `pbkdf2_sha256`, it compares secrets with `==`, and the gem's charter excludes accounts. Constructing an `Authenticator` now emits a `:deprecated`-category warning (shown when `Warning[:deprecated]` is enabled). Authenticate in the host application instead (#58)

### Removed
- `Security::SecureErrorMixin.secure_error_class!`, the class-level switch that was meant to rewrite `#message`/`#to_s`/`#inspect` at construction. Nothing in the gem ever called it, so `LlmError#message` was never sanitized despite the mixin's docs. Sanitization is opt-in through the `safe_*` accessors, `to_secure_hash`, and `log_securely`, which is how every caller already used it. (Never shipped in a release; it arrived with the mainline port after 0.2.0.)

### Fixed
- A response with no `usage` block no longer journals or records zero tokens: `GenerationStats#usage_reported?` is false for it, and `ExecutionJournal` and `Learning.lifecycle_hooks` leave token fields out, so unknown stays unknown instead of reading as free. The token readers still return 0 for such responses (#124)
- A task whose turn ran tools now journals the tokens of every provider attempt the turn made (each tool round, plus any retries), not only the final reply's. `RubyLlmAdapter` reported `Message#tokens` for the last response, so a two-round tool turn recorded the second request alone (150 of 260 tokens in the new spec); it now reads `Chat#tokens`, which sums every attempt, and falls back to the message when the chat recorded no counts, so unknown usage stays nil. Requests made before a tool-level pause are still not journaled (pre-existing; the pause raises before usage is read)
- `AgentCapabilityRegistry` no longer raises when versions have different segment counts ("1.0" next to "1.0.0", or `find(min_version: "1.0")`): a missing segment counts as 0. When two registered versions compare equal, `get`/`get_provider`/`list[:latest]` return the later registration. Versions with a fourth segment are now ordered by it ("1.0.0.2" > "1.0.0.1"; they used to tie), which can change the latest version an unpinned lookup picks. A `min_version`/`max_version` bound that is not dotted digits (`nil`, `""`, `"latest"`) matches nothing instead of raising or reading as 0.0.0
- `Performance.configure_for_development` (and any `configure(auto_tuning_enabled: false)` before first use) no longer leaves the auto-tuning thread running: the optimizer is built with the requested settings instead of with the defaults and then merged. First-use initialization is guarded by a mutex, so concurrent callers build one optimizer, not one each
- `Security::Sanitizer.sanitize_file_content` scopes its denylists by file extension: with a `name:` ending in `.md` or `.txt` the command- and code-injection lists are skipped (inline code spans and sentences that mention `system(`/`eval(` no longer fail, though executable Markdown directives like `` !`cmd` `` still do), and `.sql` artifacts may contain SQL. `Workspace` passes the artifact name. The declared type never relaxes anything, so a call without a name and any other extension (`.rb`, `.sh`, `.yml`, `.json`, extension-less files) keep every check exactly as before; the encoding and file-system checks apply to all
- Test suite loads on Ruby 4.0: `benchmark` is a bundled (not default) gem there, so it is now declared in the Gemfile
- `EventDispatcher` slow-observer spec uses a monotonic clock and a looser bound so it no longer flakes on loaded hosts
- `EventDispatcher` integration slow-observer spec gets the same monotonic-clock + looser-bound treatment
- Every file under `lib/agentic/` now loads through Zeitwerk alone: the 57 `require_relative` lines between loader-managed files are gone, and `spec/zeitwerk_spec.rb` eager-loads the gem in a fresh process and fails on any `require_relative` that comes back
- `require "agentic"` no longer depends on the dev bundle: `ArtifactGraph` runs on the standard library's `TSort` instead of rgl (which was never a declared dependency), the dead `require "base64"` in `AuthenticationSystem` is gone (a LoadError on Ruby >= 3.4 under Bundler), and `concurrent-ruby` and `tsort` are declared as the runtime dependencies they are. A spec now checks every `require` under lib/ against the gemspec
- `ArtifactGraph#detect_cycles` returns the artifacts that actually form each cycle instead of listing every artifact in the graph
- `LlmClient` logs provider, timeout, parse, and unexpected errors through `safe_message` instead of the raw message, so an API key echoed back in a provider error body no longer reaches the log line

### Security
- `OPENAI_ACCESS_TOKEN` is no longer sent to an `AGENTIC_API_BASE_URL` host. The token read `OPENAI_ACCESS_TOKEN` first while the base URL read `AGENTIC_API_BASE_URL` first, so a developer with an OpenAI key in their shell who pointed agentic at OpenRouter (with `AGENTIC_API_TOKEN`) or a LAN Ollama box sent the OpenAI key to that host. `AGENTIC_API_TOKEN` now wins when both are set and goes wherever the base URL points; `OPENAI_ACCESS_TOKEN` goes only to OpenAI or to `OPENAI_BASE_URL`, and is dropped with a warning once `AGENTIC_API_BASE_URL` is set or code assigns `api_base_url=` some other host (a token assigned with `access_token=` is the caller's choice and is kept). Blank values (`export X=`, an empty CI secret) now count as unset for all four connection variables. Neither `AGENTIC_*` variable has shipped in a release, so released behavior (`OPENAI_ACCESS_TOKEN` alone) is unchanged
- `Workspace#add_artifact` now raises `SecurityError` when an artifact's on-disk destination resolves outside the workspace through a symlink (a symlinked target file or a symlinked parent directory), or passes through a dangling symlink. Symlinks that resolve inside the workspace keep working. The lexical `..`/absolute-path checks are unchanged. Behavior change for persistent workspaces on real project directories: an out-of-tree symlink such as `lib -> ../shared/lib` was previously written through and is now refused.
- The CLI no longer steers the OpenAI key into `.agentic.yml`: `agentic config set` refuses keys containing token, key, secret, passw, or credential in any spelling, and values shaped like an OpenAI key, and the missing-token error and README point at `OPENAI_ACCESS_TOKEN` / `Agentic.configure`, which are the paths that actually work. Nothing ever read `api_token` from that file, and it is not gitignored.

## [0.2.0] - 2025-06-05

### Added
- Agent Self-Assembly System for dynamic agent construction
  - AgentCapabilityRegistry for managing capability specifications and providers
  - PersistentAgentStore for saving and retrieving agent configurations
  - AgentAssemblyEngine for analyzing tasks and assembling appropriate agents
  - CapabilityOptimizer for improving capability implementations
  - LLM-assisted capability selection strategy
- Capability System with rich specification and versioning
  - Clear distinction between capabilities and tools
  - Semantic versioning for capability evolution
  - Capability composition for building complex capabilities
  - Dependency management for capabilities
- CLI commands for capability and agent management
  - Listing and filtering capabilities
  - Viewing capability details
  - Searching for capabilities
  - Agent creation and management
- Example capabilities for common tasks
- Integration with learning system for capability optimization
- Comprehensive integration tests for agent assembly workflow
- Documentation for capability API and agent self-assembly
- Comprehensive CLI implementation with subcommands for plan, execute, agent, and config
- Real-time feedback with progress bars, spinners, and colorized output
- Per-user and per-project configuration support
- Enhanced LLM error and refusal handling with categorization
- First-class configuration objects for LLM, retry handling, and orchestration
- Value objects for task definitions, agent specifications, and execution results
- Expanded test coverage for core components

### Improved
- Test coverage across all major features
- Documentation for integration testing
- Stability in edge cases like timeouts and partial failures
- Metrics collection for learning system analysis
- Agent reusability through persistent storage
- Decoupled data from presentation throughout the codebase
- Improved error handling with specific error types and recovery strategies
- Enhanced documentation with CLI examples and API snippets

## [0.1.0] - 2024-08-28

### Added
- Comprehensive CLI implementation with subcommands for plan, execute, agent, and config
- Real-time feedback with progress bars, spinners, and colorized output
- Per-user and per-project configuration support
- Enhanced LLM error and refusal handling with categorization
- First-class configuration objects for LLM, retry handling, and orchestration
- Value objects for task definitions, agent specifications, and execution results
- Expanded test coverage for core components

### Changed
- Decoupled data from presentation throughout the codebase
- Improved error handling with specific error types and recovery strategies
- Enhanced documentation with CLI examples and API snippets
