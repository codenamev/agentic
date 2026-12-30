# ADR-025: Close the Assembly Loop (0.5)

## Status

Accepted (2026-12-18). **Amended 2026-12-29 by ADR-027:** until ADR-027's E7 passes, selection runs only the default or a composition a person approved. Evidence-driven automatic switching, including point 5 and the success test below, is suspended; scores become recommendations. Review history: `.architecture/reviews/adr-027-phase-1-adversarial.md`, third pass. Implements ADR-024's 0.5 sequencing. Tracks #126 (C18) and the failure-path follow-up from #123.

## Context

ADR-024 defines 0.5 by one test: **two runs of the same seed produce a different, recorded selection on the second run because of the first run's evidence.** A survey of the code at 0.4.0 found that no part of that loop is connected:

* **Nothing assembles at run time.**
  * `Agentic.execute` (`lib/agentic.rb:245`) and the CLI (`cli.rb:905`) both use `DefaultAgentProvider`, which builds a plain LLM agent with no capabilities.
  * `AgentAssemblyEngine#assemble_agent` is only reached from specs.
  * `TaskPlanner` is never given `registry:`, so planned tasks name no capabilities.
* **Nothing records what ran.**
  * The journal records outcomes, tokens and the model on success. It doesn't record which capabilities, versions or model a task's agent had.
  * Failure lines carry no model, and nothing records cost (C18).
* **Nothing scores or preserves.**
  * `Learning` (`ExecutionHistoryStore`, `PatternRecognizer`, `StrategyOptimizer`) is a second evidence store, parallel to the journal. It is keyed by `agent_type` rather than composition, and anonymizes descriptions down to their lengths.
  * No runtime path reaches it. `StrategyOptimizer#apply_optimizations` only logs.
* **Selection ignores history.**
  * `DefaultCompositionStrategy` ranks by requirement importance alone.
  * `PersistentAgentStore#find_suitable_agent` matches on name and description similarity, not on outcomes. Every `store` call mints a new patch version, so outcomes can't sit in agent metadata without version churn.

## Decision

The journal is the only evidence. A ledger folds journals into scores per composition. Selection reads the ledger.

1. **Composition: what a task ran with.**
   * `Agentic::Composition` is an immutable value: sorted `[{name, version}]` capabilities plus `model` and `provider`.
   * `#id` is the first 12 hex characters of the SHA-256 of its canonical JSON, so the same parts always give the same id.
   * `#signature` identifies the slot being filled: the sorted requirement names and the task's role (agent_spec name). Compositions with the same signature compete with each other.
2. **Assembly runs by default.**
   * `AssemblingAgentProvider` calls `Agentic.assemble_agent` and becomes the default for `Agentic.execute` and the CLI. `DefaultAgentProvider` stays available as an opt-out (`--no-assembly`, `assembly: false`).
   * `TaskPlanner` receives the registry on both runtime paths.
3. **Evidence on the journal.**
   * A new `agent_built` event (from `after_agent_build`) records `{task_id, description, composition_id, signature, composition, chosen_by, reason}`. `chosen_by` is `default`, `evidence` or `store`. `reason` is a one-line explanation, for example "a1b2c3 lost 0/1; trying d4e5f6 (untried)".
   * `task_failed` gains `model` when known.
   * `task_succeeded` and `task_failed` gain `cost` (USD, from RubyLLM's `Chat#cost`), only when RubyLLM can price the model. An unknown cost is never journaled as zero.
   * `ReplayedState` gains `compositions` (task_id to entry) and `costs`. Old journals replay unchanged.
4. **Ledger: what survived.**
   * `Agentic::CompositionLedger` is a JSON file, defaulting to `<agent_store_path>/../ledger.json`, written atomically.
   * `#fold(replayed_state)` adds the runs, successes, failures, declines, tokens and cost of each composition to its signature. Folding is idempotent by `plan_id`: a journal folded twice counts once.
   * The score is the smoothed success rate `(successes + 1) / (runs + 2)`, so an untried composition starts at 0.5.
   * A composition is **promoted** for its signature when it has the best score with at least `min_runs` runs (default 1), and is recorded with `promoted_at`.
   * Evaluations are optional. `#fold(state, evaluation: report)` accepts a `RubyLLM::Evaluation::Report` whose trials name task ids. It replaces the plain success with the trial's pass, for teams that want "succeeded" to mean "succeeded and was right". Offline by default (`evaluator false` plus assertions). A judge is opt-in.
   * When a journal is enabled, the orchestrator folds at `plan_completed`. Turn it off with `ledger: false` or `AGENTIC_LEDGER=off`.
5. **Selection reads the ledger.**
   * `EvidenceCompositionStrategy` wraps the default strategy. It asks a candidates source for every composition that can fill a signature:
     * the default selection
     * same-major versions of each chosen capability in the registry
     * the models listed in `LegacyConfiguration#candidate_models` (empty by default)
   * It then picks deterministically: the promoted composition, if any. Otherwise the highest score, where untried compositions score 0.5 and ties go to default order.
   * A composition with a failure and a score below `retire_below` (default 0.34, that is 0 of 1) is never picked while an untried or better candidate exists.
   * Every pick returns `chosen_by` and `reason` for the journal (point 3). There is no randomness, so the ADR-024 test is reproducible.
6. **Human oversight.**
   * `agentic ledger [show|fold JOURNAL…|forget SIGNATURE|reset]` shows scores and promotions, and lets a person fold journals by hand or erase evidence.
   * Promotion is inspectable data, never hidden state. The ledger is plain JSON in the user's directory.
7. **Remove the parallel learning stack** (ADR-024 rule 2, one evidence store):
   * `Learning` (`ExecutionHistoryStore`, `PatternRecognizer`, `StrategyOptimizer`, `Learning.lifecycle_hooks`) is removed outright.
   * Its callers move to the journal plus the ledger.
   * Also removed: the dead `AgentAssemblyEngine#calculate_agent_match_score`.

## Success test (must be in CI, offline)

`spec/integration/assembly_loop_spec.rb` does the following:

1. Registers two same-major versions of a capability, or sets two `candidate_models`.
2. Runs one seed goal through `Agentic.execute`, with WebMock-stubbed providers in which composition A fails and composition B succeeds. The journal shows `agent_built chosen_by: default` with A, then a failure.
3. Folds the journal into the ledger.
4. Runs the same seed again. The journal shows `agent_built chosen_by: evidence` with B and a reason naming A's record, then a success. B is promoted.
5. Runs a third time, which picks B with `chosen_by: evidence` (promoted).

## Consequences

**Positive**
* One evidence store, and every selection explains itself in the journal.
* Model choice becomes a hypothesis that gets tested, as WORLD.md roadmap item 4 asks.

**Negative**
* Breaking: the default provider changes, and `Learning` is gone. Anyone calling `Learning.lifecycle_hooks` moves to the journal.
* Ledger growth is bounded by the number of signatures and compositions, not by the number of runs. That is fine at CLI scale. A future store can replace the JSON file behind the same `#fold` and `#lookup` methods.

**Deferred**
* LLM-judged evaluations by default.
* Exploration beyond "untried before retired" (bandits).
* Sharing a ledger across machines.
* `VerificationHub` in the orchestrator path.
