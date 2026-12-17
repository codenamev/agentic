# ADR-024: Reorient Around the Assembly Loop, With RubyLLM as the Runtime

## Status

Accepted (2026-12-17)

Supersedes the "deprecated, then removed" path in ADR-023 for `HumanIntervention::Portal`. Tracks #22, #69, #70, #71, #98, #100, #101.

## Context

0.3.0 shipped a plan-and-execute library. WORLD.md (approved 2026-12-17) describes something else: agents that assemble themselves from versioned parts, run, prove what worked, and keep it. That is the loop **Seed → Assemble → Operate → Prove → Preserve**, under human governance.

The code does not match that loop yet:

* **RubyLLM only carries requests.** `RubyLlmAdapter` accepts and returns OpenAI-shaped hashes and pins `provider: :openai`. `StructuredOutputs` emits OpenAI `response_format`. Agentic can only reach OpenAI-compatible endpoints, so WORLD.md roadmap item 4 (provider and model as part of the hypothesis) can't be done.
* **RubyLLM 2.x now ships what we built ourselves.** That includes tool approvals and pausing that persist across processes, a tool-loop cap, usage and cost tracking per attempt with fallbacks, MCP, OpenTelemetry tracing, `RubyLLM::Evaluation`, and typed judgments.
* **About 7k of `lib/`'s ~30.7k lines are outside the loop.** Nothing reaches them: `Performance` (#98), `Configuration` schemas (#100), `HumanIntervention` and its CLI (#101), `Learning::CapabilityOptimizer` (#70), `CriticFramework` and `AdaptationEngine` (#71), and `PlanOrchestratorConfig` (#69).
* **Nothing connects Prove → Preserve → Assemble.** Learning records history, but nothing it records changes which capability or composition gets selected next time.

## Decision

1. **RubyLLM is the runtime, not something behind an adapter.** Agentic uses `RubyLLM::Chat`, `RubyLLM::Tool` and RubyLLM's schema support directly. The OpenAI-shaped `chat(parameters:)` contract goes away. Provider, model and parameters are set per run. The tighter coupling is intended: WORLD.md already states "providers come through RubyLLM".
2. **When RubyLLM ships a feature, we delete our copy.** Agentic keeps only what RubyLLM doesn't do:
   * plans as data
   * the journal, and resuming across a task graph
   * the versioned capability store
   * assembly and composition
   * learning that feeds selection
3. **Capabilities and agents are one kind of thing.** A capability is a versioned, specified `RubyLLM::Tool`, and an agent is a capability other agents can call.
4. **Unreached subsystems are removed outright,** with no deprecation cycle (we're pre-1.0). Removal list for 0.4: `performance/`, `Configuration` schemas, `human_intervention/` plus `agentic intervention *`, `Learning::CapabilityOptimizer`, `CriticFramework`, `AdaptationEngine`, `PlanOrchestratorConfig`. Each removal PR first greps to confirm nothing reaches the code, then lists what it deleted in CHANGELOG under "Removed".
5. **Plan-and-execute is split, not dropped.**
   * `ExecutionPlan`, `PlanOrchestrator` and `ExecutionJournal` stay in core. They are the Operate and Prove stages: assembly produces a plan, the orchestrator runs it, and the journal is the evidence.
   * `TaskPlanner` (the LLM breaks a goal into tasks) becomes one assembly strategy behind an interface. It stays in the gem until a second strategy exists. Whether it moves to its own gem is decided after 0.5.

## Sequencing

* **0.4, a release that removes code:** points 1–4. Success means `lib/` shrinks substantially, the suite passes against at least two providers (one VCR cassette set each), and the 0.3 plan JSON still loads.
* **0.5, closing the loop:** replayed journals and `RubyLLM::Evaluation` score each composition, the winners get promoted in the store, and selection reads those scores. Success means two runs of the same seed produce a different, recorded selection on the second run because of the first run's evidence.

Release timing and version numbers stay the maintainer's call.

## Consequences

### Positive
* The core becomes small enough to audit in an afternoon, as WORLD.md asks.
* Real provider choice, which roadmap item 4 needs.
* Development effort goes to the one link (Prove → Preserve → Assemble) that makes the gem self-assembling.

### Negative
* Breaking changes for anyone calling the removed subsystems or `LlmClient#chat(parameters:)`.
* Agentic now follows RubyLLM's major versions. A RubyLLM 3.0 means an agentic release.
* ADR-023 point 7 already relies on the undocumented `ToolCallState`. Its contract spec becomes load-bearing.

### Open
* Does `Observability` (2.9k lines) shrink to journal events plus RubyLLM's OpenTelemetry tracing? Measure during 0.4, decide in its own PR.
* What does the assembly-strategy interface look like? Design it when the second strategy arrives, not before.
