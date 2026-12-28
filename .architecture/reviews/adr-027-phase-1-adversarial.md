# Architecture Review: ADR-027 Phase 1 (PR #174), adversarial

## Review Overview

**Target:** PR #174, "ADR-027 Phase 1: record-keeping first", branch `phase1/record-keeping` @ 07dec32.
**Date:** 2026-12-28
**Participants:**
* Alex Rivera (Systems Architect) and Taylor Kim (Agent Systems Engineer)
* Morgan Taylor (AI Security Specialist)
* Jamie Chen (AI Agent Domain Expert) and Jordan Lee (AI Performance Specialist)
* Sam Rodriguez (Maintainability Expert) and Riley Park (Ruby Ecosystem Expert)
* the Pragmatic Enforcer

**Method:** five reviewers, each told to break the PR rather than summarize it. Every finding needed file:line and, where possible, a reproduction run on a scratch copy, offline, with no keys. Findings without support were discarded. The ai-software-architect MCP server was unavailable when the review began, so member perspectives were applied from `.architecture/members.yml`. Its ADR index, once connected, added ADR-023 and ADR-009 to the scope. Each reviewer's full notes are in `adr-027-phase-1/`.

**Overall verdict: not mergeable as is.** The suite passes (1,746 examples, every Ruby in `bin/ci-local`), and the PR's own self-report said all ten points were done. Even so, the reviewers found **five blockers**, several reproduced independently by two or three of them. The record-keeping foundations are mostly sound: migration, atomic writes, cost counted once, isolation of the judge, and run-prefixed ids all hold. The failures cluster in three places: **verdict integrity**, **what counts as a failure**, and **identity**.

## Blockers

| # | Finding | Found by | Where | Reproduction |
|---|---|---|---|---|
| B1 | **A promote can rest on nothing.** `record_verdict` accepts a verdict with no trials, with trials from another composition or slot, with unjudged trials, with a caller-supplied future `decided_at` and no expiry, or with a backdated plan date. The `uses` limit is recorded but never enforced. Promoting a candidate with no trials in its slot then crashes selection with a `NoMethodError` in `choose`, breaking assembly for that slot | systems, security, domain | `composition_ledger.rb:224-238`; `evidence_composition_strategy.rb:121` | A zero-trial verdict is valid and promotes; `uses: 0` still promotes; `choose` raises |
| B2 | **A newer reject doesn't override an older promote.** `Standing#promotion` takes the latest *promote* and ignores later rejects or inconclusives, so a composition re-proved and rejected stays promoted until the old verdict expires (90 days) | systems, security, domain | `composition_ledger.rb:107-109` | `[promote, reject]` keeps `promoted_id` set |
| B3 | **Outages and errors count as composition failures, and scores can only fall.** Errored and timed-out runs are counted as failures without any verdict source, while unjudged completions move nothing. This contradicts ADR-027 point 1. A 429 or 5xx burst gives 0/4 for a task; one 401, which pauses the task for a human under ADR-023, is charged as a failure. With no scorer, a single burst retires the default composition for good, and nothing can bring it back | domain, maintainability, systems | `composition_ledger.rb:369-386` | 20 good runs plus one 429 score 0/1, the default is retired, and the alternative is picked forever |
| B4 | **The agent's workspace can overwrite authoritative records** (#175). File-generation artifacts can replace `ledger.json` with a forged verdict, or rewrite the journal mid-run so a real failure folds in as a pass at `plan_completed`. This works with `verify: true` | security | `workspace.rb:393-403`; no path check in `cli.rb:1473` | Forged ledger promotes; rewritten journal turns a failure into a pass |
| B5 | **Following the README's capability examples now breaks assembly.** Standard capabilities occupy the names and versions the README tells users to register, so the new conflict check raises `CapabilityConflictError`. If it fires before assembly starts, `@agent_capability_registry` stays nil and every later call fails for the process. The `spec_helper` registry reset hides this: without it, the suite fails depending on seed (seed 1: 5 failures, seed 2: 16) | maintainability | `agent_capability_registry.rb:76-81`; `agentic.rb:315-335`; README `:547-567`, `:620-647`; `docs/agent_capabilities_api.md` | README snippets raise; assembly never starts |

## Major

| # | Finding | Found by | Where |
|---|---|---|---|
| M1 | **"One retry layer" isn't met.** `RetryHandler`'s 4 tries sit inside `PlanOrchestrator`'s 4 task attempts: still 16 HTTP attempts per task on a persistent 429 or 5xx, and backoff is now about 30 s per task, against about 6 s. RubyLLM's own retries are confirmed off. Non-retryable errors are still sent once | domain, systems | `retry_handler.rb`; `plan_orchestrator.rb` task retry |
| M2 | **Truncation is worked out in three places, and they disagree.** The journal's `outcome_fields`, the ledger's `outcome` and `Trials::Subject#truncated?` differ. Replay still lists a truncated reply in `completed_task_ids` and `outputs`, so `--resume` reuses half an answer. The runner records a truncated or errored trial as not failed and makes the verdict invalid, but `--fold` stores it in the ledger as a failure, which writes experiment 001's artifact into the authoritative record | maintainability, domain | `execution_journal.rb` `outcome_fields`; `composition_ledger.rb:384`; `runner.rb:315` |
| M3 | **Errors give a valid verdict.** Truncation invalidates a verdict, but provider errors don't: a candidate hit by 503s on half its tasks gets a valid reject (p = 0.002) | domain | `runner.rb` validity flags |
| M4 | **The ceiling and floor rule is too broad.** It invalidates clear results that the bound doesn't make impossible: current 100% vs candidate 40% (p = 0.0005) is reported inconclusive, and a floor suppresses a clear promote. A bound should block only the direction it makes impossible | domain | `runner.rb:396-419` |
| M5 | **Content identity misses behaviour changes,** so changed code inherits old evidence. Missed: inherited and mixin methods; singleton methods; constant values, such as a prompt kept in a constant; rules' lambdas; delegated services; and `compose_fn` and dependency hashes. Hashes also depend on the Ruby minor version (`iseq.disasm`), so upgrading Ruby silently re-keys every composition | security, systems, maintainability, domain | `agent_capability_registry.rb:34-61` |
| M6 | **Evidence can be misattributed or rewritten.** | security, systems, maintainability | `composition_ledger.rb:207-213`; `execution_journal.rb:249, 397-403` |
| | * A re-fold of an edited journal that reuses an attempt id replaces the recorded trial wholesale, so a failure becomes a pass | | |
| | * A caller's `id:` becomes a line's identity, so two lines sharing one collapse on replay and a `task_failed` silently disappears without being counted as damage | | |
| | * When `resolve_agent` raises, the failure is charged to the previous attempt's composition | | |
| | * The ledger trusts the journal's claimed `composition_id` without recomputing it | | |
| | * `trial_record` lines are trusted in any journal | | |
| M7 | **The plan's hash is never checked against anything.** An edited `plan.json`, rewritten with its new hash, passes, and `AnalysisPlan.read` has no caller in `lib/` | security, pragmatic | `analysis_plan.rb`; `composition_ledger.rb` |
| M8 | **Host, judge and use changes don't force re-proof.** The host isn't in the composition id, and `verdict.model` and `verdict.judge` are never read at selection (ADR-027 point 4, re-prove on change) | systems | `composition.rb`; `evidence_composition_strategy.rb` |
| M9 | **Trial-runner verdicts can't reach runtime selection.** The runner and `AssemblingAgentProvider` hash instructions and parts differently, so identical setups get different composition ids | systems | `trials/assembly.rb` vs `assembling_agent_provider.rb` |
| M10 | **The CHANGELOG and README miss breaking changes, and the migration is one-way.** | maintainability, systems | `CHANGELOG.md`; README |
| | * Missing from the CHANGELOG: new required members on `Runner::Result`; `Standing` and `Entry` shape changes; the journal `id` semantics; `CompositionLedger.new(min_runs:)` now raising; the Ruby-version hash dependence; the B5 conflict | | |
| | * The default workflow has no verdict source, and nothing tells users that scores can't rise without one | | |
| | * After a fold, 0.5 reports the ledger as damaged and suggests a `reset` that would also wipe the kept legacy evidence | | |

## Minor (selected)

* **Duplicated rule:** the invalid → inconclusive rule exists in both `runner.rb:419-426` and `verdict.rb:82-86`, and `runner.rb:228` undoes one with the other (pragmatic).
* **Output collisions:** the trial runner overwrites `plan.json`, `manifest.json`, `summary.json` and `verdict.json` in a reused `--out`, or when two runs start in the same second.
* **Ledger growth and speed:** the ledger rewrites the whole file on every fold and never compacts. Journal replay became more quadratic: 32k attempts take 17.2 s, against 2.3 s on main. Lookup is linear: 100k trials take 0.24 s and 431 MB RSS.
* **Thread safety:** the conflict check isn't atomic.
* **Error details:** `CapabilityConflictError` carries no name or version.
* **Style:** String vs Symbol keys are mixed across records.
* **Small leftovers:** about 55–110 lines of code can be removed (pragmatic m1–m5).

## Checked and found sound

* **Migration:** format-1 ledgers and journals load as legacy, aren't counted, and survive a fold. The failure before a retry, which main lost, is now kept.
* **Writes:** ledger writes are atomic (flock, temp file, fsync, rename).
* **Cost:** retried attempts' cost is journaled once. Token, cost and decline totals match main.
* **Secrets:** nothing new writes keys or headers.
* **Retries:** RubyLLM retries stay off even when user config sets them.
* **Injection:** none found.
* **Verdict edge cases:** an invalid verdict reads as inconclusive and an expired one as unknown. Zero-width intervals, single tasks, a plan postdating its first trial, budget stops and expiry are handled.
* **Truncation and duplicates:** truncation is never a pass, and duplicate lines are charged once.
* **Ids and refolds:** run-prefixed trial ids hold, and refolding is idempotent for unedited journals.
* **ADR-023:** pause → answer → resume works across two processes.
* **ADR-009:** auth, tool-input-required, round-limit, refusal and parse errors are never retried.
* **Scope:** no Phase 2 or 3 leakage, and the kill criterion's simple promotion rule is what's implemented (pragmatic).

## What this says about process

The implementing agent's self-report said all ten points were done, the suite was green on four Rubies, and 12 regression specs passed. Five blockers survived all of that. They were found only by reviewers told to attack the evidence system, with reproductions required. This is the premise of E8 stage B (#170), seen in our own process: **a builder's own checks aren't evidence that the builder is right.** Keep adversarial review with required reproductions as the gate for any change to the evidence system, not just Phase 1.

## Recommended fix order

1. **B1 and B2, verdict integrity.**
   * `record_verdict` validates its input: the cited trials exist, belong to the candidate's composition and signature, are judged, and the count is at least 1. The plan record is stored and checked, and its date and hash are compared (also covers M7).
   * `decided_at` comes from the ledger, not the caller. Expiry is required.
   * The latest valid verdict per candidate decides: a reject or inconclusive revokes a promote.
   * Selection never dereferences a missing entry. `uses` is enforced or removed.
2. **B3 and M2–M3, failures.**
   * A new **errored** outcome moves no score, like unjudged, and is reported separately. An auth or intervention pause isn't a failure.
   * Truncation is defined once, and the journal, the ledger and the runner all use that definition. Replay doesn't treat a truncated reply as completed.
   * A verdict whose trials include errors above a threshold is invalid.
3. **B4:** refuse to start when the journal, ledger, store or trial output lies inside the workspace, after resolving symlinks.
4. **B5:**
   * Re-registering a standard capability at its built-in version is allowed as an explicit override that gets a new identity, or is documented and the README changed. Either way, the README and docs examples must run.
   * Fix `initialize_agent_assembly` so a conflict doesn't leave the registry nil.
   * Remove the `spec_helper` crutch, or replace it with a public reset.
5. **M1:** one retry layer, as in ADR-027 point 6. Either the orchestrator's task retry or `RetryHandler`, not both; restore the latency budget.
6. **M6:** a re-fold may change only the verdict fields of an existing trial. Reject caller-supplied ids that collide, and report the collision as damage. Charge a build failure to no composition. Recompute the composition id from the stored composition. Accept `trial_record` lines only with their run's manifest.
7. **M5:** hash what a capability actually is: its method resolution order, constants, dependencies and `compose_fn`. Use a hash that's stable across Ruby versions, such as normalized source plus versioned metadata instead of `iseq.disasm`. Where it can't be complete, document the gap.
8. **M4, M8, M9, M10:** direction-aware bounds; host in the identity and re-proof on judge, host or use change; one identity scheme shared by the runner and the runtime; and the CHANGELOG, README and migration fixes.

Minors can follow in a later PR. Every fix needs a regression spec built from the reviewers' reproductions (in `adr-027-phase-1/` and the scratch copies they name). E8 stage B remains the acceptance test after the fixes.
