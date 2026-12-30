# Architecture Considerations for Agentic

## Core Architecture Vision

Agentic aims to be a domain-agnostic, self-improving framework for AI agent orchestration that assembles agents from small, versioned parts and keeps what works (WORLD.md: Seed → Assemble → Operate → Prove → Preserve). Plans are what assembly produces and what the orchestrator runs. This document outlines the architectural considerations for creating a robust, extensible system.

## System Layers

### 1. Foundation Layer

**Purpose**: Provides core abstractions and fundamental capabilities.

**Components**:
- **AgentRegistry**: Central registry for managing different agent types
- **CapabilityManager**: Handles extensible agent abilities and tools
- **MetaLearningSystem**: Enables cross-execution improvements and adaptation
- **ObservabilityEngine**: Central coordinator for real-time event streaming and observability

**Design Principles**:
- Dependency injection for all components
- Registry pattern for plugin management
- Abstract interfaces for all core functionalities

### 2. Runtime Layer

**Purpose**: Manages the execution of tasks and plans.

**Components**:
- **TaskFactory**: Creates task instances from specifications
- **PlanOrchestrator**: Manages workflow execution
- **ExecutionContext**: Maintains state during execution
- **Task**: Represents individual units of work
  - Properties: id, description, agent_spec, input, output, status
  - Behaviors: initialization, performance, verification
- **TaskResult**: Encapsulates the outcome of task execution
  - Properties: task_id, success, output, failure
  - Behaviors: result inspection, serialization
- **TaskFailure**: Captures detailed failure information
  - Properties: message, type, timestamp, context
  - Behaviors: error contextualization, serialization

**Design Principles**:
- State management through immutable objects
- Event-driven communication between components
- Transaction-like semantics for task execution
- Observable pattern for task state notification
- Streaming observability for real-time insights
- Result-oriented failure handling

### 3. Verification Layer

**Purpose**: Ensures quality and correctness of execution through standardized verification strategies.

**Components**:
- **VerificationHub**: Coordinates verification strategies with confidence scoring
- **StrategyFactory**: Standardized factory for creating verification strategies
- **VerificationHelpers**: Convenience methods for common verification patterns
- **Verification Strategies**:
  - Schema validation with configurable strictness
  - LLM-based evaluation with retry logic
  - Quantitative metrics analysis
  - Goal alignment checking

**Design Principles**:
- Factory pattern for strategy instantiation
- Standardized configuration interfaces across all strategies
- Consistent error handling with detailed context
- Observer pattern for reporting and monitoring
- Progressive verification with escalation paths

**v0.3.0 Architectural Improvements**:
- **Interface Standardization**: Unified factory patterns with dynamic instantiation eliminate case-statement bottlenecks
- **Configuration Unification**: All verification strategies use consistent configuration schemas with validation
- **Error Handling Standardization**: Security-aware error hierarchy with structured logging and retry mechanisms
- **Dependency Injection**: Unified approach using keyword arguments for better extensibility
- **Testing Enhancement**: Simplified mocking and testing through consistent interfaces

### 4. Extension System

**Purpose**: Enables adaptation to different domains and use cases.

**Components**:
- **PluginManager**: Handles third-party extensions, registration, and lifecycle
  - Plugin discovery and auto-loading
  - Enable/disable functionality
  - Metadata tracking for version management
  - Event hooks for plugin lifecycle events
- **DomainAdapter**: Integrates domain-specific knowledge
  - Context-aware adaptation of prompts, tasks, and verification
  - Domain knowledge repository
  - Custom adapters for different components
  - Pluggable adaptation strategies
- **ProtocolHandler**: Standardizes external system connections
  - Uniform interface for different communication protocols
  - Configuration management
  - Request/response standardization
  - Error handling and logging

**Design Principles**:
- Interface-based contracts for extensions
- Composition over inheritance
- Versioned APIs for stability
- Progressive enhancement of functionality
- Defensive programming with graceful degradation
- Standardized logging and error reporting

## Learning System (removed in 0.5)

The parallel `Learning` stack (`ExecutionHistoryStore`, `PatternRecognizer`, `StrategyOptimizer`) was removed in 0.5 (ADR-025, point 7): it kept a second evidence store that nothing read back. Evidence from past runs lives in one place: the execution journal (`ExecutionJournal`, `ReplayedState`) plus the composition ledger, which feeds agent selection (ADR-025).

## Records and the Outside Items (ADR-027 Phase 1)

**Records**: the journal (one line per event, each with a stable id; every attempt kept), trial records in the composition ledger (one per attempt, keyed by that id, with `completed`, `passed`, `failed`, `truncated`, `errored`, `declined` and `finish_reason` kept apart by one rule, `Agentic::Outcome`), verdicts (`Agentic::Verdict`) and analysis plans (`Agentic::AnalysisPlan`). Ledger totals are computed from trial records on read, never stored. Evidence is keyed by composition id; a composition's identity covers each part's name, version, content hash and mount, the instructions, the settings and the requested model. The signature is a label. A completed run nothing judged is unjudged and moves no score, and so is an errored one (an outage, a pause for a person); a truncated reply or the composition's own error is a failure. Until E7 passes, **only a person changes what runs** (ADR-027, amending ADR-025): selection runs the composition whose approval is in force, or the default. Scores, verdicts and health breakers are shown, never acted on, except that an open breaker makes an approved composition give way to the default. An approval cites a valid, unexpired promote by a judge listed in configuration; a later verdict that disagrees ends it for good. The ledger derives each verdict from trials a run registered before it started, under a plan within the configured `proof_limits`, and it has to survive its missing trials. Errors outside the composition (an allowlist, and machine or network faults, `Agentic::EnvironmentalCause`) move no score.

**Outside items**: eight things stay outside the system's control. Where each lives, and who writes it:

| Item | Where | Written by |
|---|---|---|
| The judge | `Trials::Judge`, the suite's `judge` | the suite's author; run in a separate process |
| Hidden checks | the suite's assertions and scorers | the suite's author; never put in a prompt or a tool |
| Rules of proof | the matrix's `decision`, `ceiling`/`floor`, `Trials::Statistics.decide`, `AnalysisPlan` | a person, before the run; the runner hashes the plan |
| Safety floor | tool approvals and denials (ADR-023), `Security` configuration | a person, through configuration |
| Authoritative records | the journal, trial journals, the ledger's trials and verdicts | **the runtime, in-process** (see below) |
| The rule for changing them | the ADRs | a person |
| Budget | `agentic trial --budget`; tool round and call limits | a person, through options and configuration |
| Restore copy | none in agentic; keep journals and `ledger.json` under version control or backup | a person |

Nothing in the runtime writes the judge, the hidden checks, the rules of proof, the safety floor, the budget or the restore copy. A run given a workspace refuses to start when its journal, ledger or agent store resolves inside it, symlinks followed (`Agentic::OutsideRecords`, #175), so the agent's artifacts can't overwrite them. One place still lets the runtime touch an authoritative record, Phase 2 work: `ExecutionJournal` is written by the run it records, and folds into the ledger at `plan_completed`. What a fold can do is narrowed: a trial's verdict comes from a `trial_record` line only for a trial its run registered in the ledger before it started, while the run is open; a re-fold may change only a trial's verdict fields; and a trial is charged to the composition recomputed from what its journal recorded.

## Observability System

**Purpose**: Provides real-time insights into system execution and behavior through unified event coordination.

**Components**:
- **ObservabilityEngine**: Central coordinator unifying all observability events and streaming
- **EventDispatcher**: Unified event interface replacing multiple parallel event paths
- **EventPipeline**: Performance-optimized batched event processing with priority queues
- **EventContext**: Hierarchical correlation system for multi-agent orchestration
- **LocalObserver**: Console and file-based event recording
- **EventInterface**: Standardized interface contract for all event systems
- **BaseEventSystem**: Common implementation with thread-safe observer management

**Design Principles**:
- Unified event coordination through single ObservabilityEngine
- Standardized interfaces for consistent behavior across components
- Non-blocking streaming to prevent execution delays
- Pluggable observer backends (local, remote, custom)
- Thread-safe concurrent event processing
- Backward compatibility with existing Observable pattern

**v0.3.0 Architectural Improvements**:
- **Event System Unification**: Consolidated multiple parallel event paths into unified EventDispatcher
- **Performance Optimization**: Batched processing with priority queues reduces memory usage by 30-50% and latency by 20-40%
- **Correlation Enhancement**: Hierarchical EventContext enables sophisticated multi-agent workflow tracking
- **Interface Standardization**: Consistent event emission patterns across all components
- **Memory Efficiency**: Circular event buffers with configurable retention prevent memory growth
- **Streaming Consolidation**: Merged CLI streaming observers into unified interface

**Stream Types**:
- **Task Execution Streams**: Intermediate steps, progress updates, and performance metrics
- **Agent Assembly Streams**: Capability analysis, selection reasoning, and construction steps
- **Plan Building Streams**: Goal analysis, task generation, and dependency resolution
- **Orchestration Streams**: Scheduling decisions, resource allocation, and execution coordination
- **LLM Interaction Streams**: Token usage, response times, and content flow

## 5. Human Interface Layer

**Purpose**: Lets a human stop, read, or redirect a run at any step.

**Components** (ADR-023):
- **Journal-based pause and resume**: a task that needs a human fires the `task_awaiting_human` lifecycle hook and is recorded in the `ExecutionJournal`; nothing else in the plan waits on it
- **Tool approvals and questions**: `ToolAnswers` and `JournalToolCallState` carry a human's answers to paused tool calls across processes
- **CLI**: `agentic pending` lists paused tasks; `agentic execute --plan PLAN --journal JOURNAL --resume --answer TASK_ID=ANSWER` resumes them

The 0.3 Human Intervention Portal (request lifecycle, workflow templates, RBAC authentication, monitoring and alerting, and the `agentic portal` CLI) was removed in 0.4 (ADR-024, #101): nothing in the runtime reached it, and the journal is its replacement.

## Critical Human Intervention Points

1. **Ethical Boundaries**: Human approval for ethically sensitive tasks
2. **Domain Expertise Gaps**: Specialized knowledge provision
3. **Novel Situation Handling**: Guidance for unprecedented scenarios
4. **Success Criteria Definition**: Establishing nuanced evaluation metrics
5. **Error Recovery**: Intervention when automatic recovery fails
6. **Agent Selection Validation**: Confirming appropriate agent assignments
7. **Resource Authorization**: Approving access to restricted resources
8. **Strategic Direction**: High-level course correction
9. **Confidence Thresholds**: Proceeding despite uncertainty
10. **Final Output Validation**: Approving complete solutions

## Implementation Strategy

1. **Layered Development**:
   - Start with core execution components
   - Add verification layer
   - Implement learning capabilities
   - Enhance human interface

2. **Progressive Automation**:
   - Begin with high human oversight
   - Track intervention patterns
   - Gradually automate common interventions
   - Build intervention knowledge base

3. **Extensibility First**:
   - Define clear extension points
   - Create minimal implementations
   - Document interfaces thoroughly
   - Provide example extensions

4. **Continuous Verification**:
   - Implement metrics collection early
   - Establish performance baselines
   - Create automated verification
   - Build regression test suite

## Data Flow

```
Goal → TaskPlanner → Tasks → PlanOrchestrator
  ↓
Agent Selection → Task Execution → Verification
  ↓                    ↓
ExecutionJournal ← task_awaiting_human (pause)
  ↓
agentic pending → --resume --answer → Final Output
```

With verification points at each transition. A task that needs a human pauses in the journal; a human answers and the run resumes from the journal (ADR-023).

## Implementation History

### Completed ✅
1. ✅ Implement the Task class with result-oriented failure handling
2. ✅ Implement TaskResult and TaskFailure supporting classes
3. ✅ Add Observable pattern for task state notification
4. ✅ Create PlanOrchestrator for task execution with Async
5. ✅ Implement verification hub and basic verification strategies
6. ~~Implement AdaptationEngine for feedback-driven adjustments~~: Removed in 0.4 with `CriticFramework` (ADR-024, #71). Neither had a caller; the live feedback seam is `lifecycle_hooks` plus the journal and composition ledger (ADR-025)
7. ✅ Implement Extension System components (PluginManager, DomainAdapter, ProtocolHandler)
8. ~~Implement Learning System components (ExecutionHistoryStore, PatternRecognizer, StrategyOptimizer)~~: Removed in 0.5 (ADR-025, point 7). Replaced by the journal (`ExecutionJournal`, `ReplayedState`) plus the composition ledger
9. ✅ Implement metrics collection
10. ✅ Implement Streaming Observability System (unified ObservabilityEngine, standardized interfaces)
11. ✅ Refactor CLI Layer
12. ✅ **v0.3.0 Interface Standardization**: Unified factory patterns, event system consolidation, error handling standardization, configuration unification

13. ~~**Human Intervention Portal Implementation**~~: Removed in 0.4 (ADR-024, #101) along with the `agentic portal` CLI. Replaced by journal-based pause and resume (ADR-023)
14. ~~**Configuration System Enhancement**~~: Removed in 0.4 (ADR-024, #100). The schemas were registered at boot and read by nothing; runtime config is `LegacyConfiguration`, `LlmConfig` and `AgentConfig`
15. ~~**Performance Framework**~~: Removed in 0.4 (ADR-024, #98). Nothing in the runtime reached it
16. ✅ **Security System Enhancement**: Environment-aware sanitization and structured error handling
17. ✅ Performance validation of all v0.3.0+ improvements achieved (30-50% memory reduction, 20-40% latency improvement)
18. ✅ Comprehensive integration testing for all standardized interfaces

### What comes next
The roadmap lives in WORLD.md (ROADMAP section). ADR-024 sets the order: 0.4 removes unreached code and uses RubyLLM directly; 0.5 closed the Prove → Preserve → Assemble loop (ADR-025): the journal records what each task ran with, the composition ledger scores it, and selection read the scores. ADR-027 suspended that last step: until E7 passes, a person approves any change to what runs. Next: analyses and proposals over the journal (#142).

For detailed design documentation on specific architectural decisions, see the @.architecture/decisions/adrs directory, which contains in-depth analysis of:
- Task Input Handling
- Task Output Handling
- Task Failure Handling
- Prompt Generation
- Task Observable Pattern
- Adaptation Engine (removed in 0.4, see ADR-024)
- Extension System
- Learning System (removed in 0.5, see ADR-025)
- Streaming Observability
- v0.3.0 Architectural Refactoring (unified interfaces, component separation, factory patterns)
- Human Intervention Portal (removed in 0.4, see ADR-023 and ADR-024)
- Configuration System (removed in 0.4, see ADR-024)
- Performance Framework (removed in 0.4, see ADR-024)
- Security System (environment-aware sanitization and structured error handling)

## Conclusion

This architecture provides a flexible, extensible framework for AI agent orchestration that can adapt to different domains while maintaining quality through verification and human oversight. The system is designed to improve over time through learning from execution history and human feedback.
