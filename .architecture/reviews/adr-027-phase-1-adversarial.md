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

---

## Second pass (2026-12-28, against the fix pass 6d24609..d54003f)

**Method:**
* **Reviewers:** three, aimed at the fixes and at the fixer's ten self-reported uncertainties: integrity (Morgan Taylor and Alex Rivera); semantics, cost and migration (Jamie Chen and Jordan Lee); maintainability, Ruby and scope (Sam Rodriguez, Riley Park and the Pragmatic Enforcer).
* **Same rules:** break it, with reproductions on scratch copies. The notes are in `adr-027-phase-1/second-pass/`.
* **What the fix pass held:** all 44 of its regression specs fail on 6d24609 for the targeted bug and pass on d54003f, verified by the lead. `bin/ci-local` passes on four Rubies (1,812 examples).

**Verdict: still not mergeable.** The fixes closed the first pass's blockers as written. They exposed two deeper ones, and **one was created by the fix pass itself**.

### Blockers

| # | Finding | Where |
|---|---|---|
| X1 | **Verdicts are asserted, not derived, and anyone can be the judge.** `record_verdict` now checks the cited trials' provenance. It never checks that the outcome follows from them, that they cover the plan's sample size, or that the judge is configured: the judge is a caller-written hash, and the runtime passes no `judge:`. One verdict by `{"name":"anyone"}`, citing one *failed* trial, retires the real judge's promote, and selection then picks the attacker's candidate. A promote is accepted at 0/2 vs 1/1, citing 1 trial against a planned 40. An inconclusive from any judge revokes every promotion in the slot | `composition_ledger.rb:398-415, 129`; `evidence_composition_strategy.rb:54` |
| N1 | **A broken composition is never charged** (introduced by the B3 fix). Every error outside a four-item list counts as "errored", and moves no score. Any `RubyLLM::Error` not mapped to a more specific class becomes `LlmServerError`. That covers 404 for a retired model, 422, 409, 413 and `ArgumentError` from the agent. Repro: a 404 every run, and the broken default is picked 6 of 6 times; a promoted composition that starts returning 404 stays promoted until expiry | `outcome.rb:33,65-81`; `ruby_llm_error_map.rb:33` |

### Major

| # | Finding |
|---|---|
| X2 | A caller-chosen `Verdict#id` overwrites a stored verdict, with nothing recorded in `conflicts` (`composition_ledger.rb:302`) |
| X3 | An unknown host (`host_for` returns nil) matches any host, so a promotion proved on api.openai.com applies when RubyLLM points elsewhere |
| X4 | A change in the reported model or library versions doesn't force re-proof. They're recorded but never read |
| X5 / R2-M1 | Code in any gem, including agentic's own `FileGenerationCapability`, is hashed by name only. A gem upgrade keeps the hash and the evidence. The docs claim the version is recorded; it isn't |
| R2-M2 | `MAX_DEPTH = 3` drops longer delegation chains from the hash |
| R2-M3 | `ContentIdentity` (199 lines, 39% of the fix pass) is heavier than M5 needs. Its heuristics cause X5 and R2-M2. A simpler alternative is about 40 lines: hash user-owned source files' bytes plus the constant values used |
| X6 | Judge verdicts can be rewritten. Folding a copy of a failed trial journal with an evaluation turns the fail into a pass. Hand-written `manifest.json` and `plan.json` make any journal count as a trial run, and plan timing trusts the journal's own timestamps |
| N2 | A truncated reply still counts as success in the live run (`plan_orchestrator.rb:772`). Dependents consume the half answer, and `--resume` reruns only the truncated task |
| N3 | `RetryHandler` ignores `Retry-After`: a 429 asking for 20 s gives 4 attempts over 8.2 s, then fails |
| N4 | `max_errors: 0` invalidates a paid verdict on one transient error. The chance of a valid verdict over 200 requests is 37% at a 0.5% error rate |

**Minor:** 21 in all, across the three notes. They include:
* a registry race between two user replacements;
* the case-insensitive workspace bypass on macOS when the workspace doesn't exist yet;
* hard links;
* hashing triggers `autoload` and `const_missing`;
* the hash reads the file on disk, not the loaded code;
* Prism's constraint has no upper bound;
* composed capabilities keep the replaced default;
* `reset_assembly!` during a run;
* dead code;
* two duplicated rules;
* legacy-backup re-parsing slows folds about 2x;
* replay is still quadratic.

### Held
* **B2:** a later verdict revokes an earlier one, including two in the same millisecond.
* **Verdict shape and plan checks:** B1's shape checks and M7's plan hash and date checks hold. `recorded_at` comes from the ledger's clock.
* **B4:** symlinks, `..`, relative paths and case variants of an existing directory are refused.
* **M6:** a re-fold may change only verdict fields.
* **M1:** 4 attempts per persistent failure, and ADR-009's never-retry classes still hold.
* **Outages:** 429, 5xx, timeouts, network errors and 401 move no score.
* **M4:** the bounds hold at their edges.
* **Migration against real 0.5.0:** it behaves as the CHANGELOG says in both directions.
* **Hash stability:** stable across Ruby 3.3, 3.4, 4.0 and 4.1, and across Prism 0.19, 1.5 and 2.3.
* **Docs, CHANGELOG and YARD:** the docs snippets really run; CHANGELOG and YARD are complete.
* **Scope:** no Phase 2 or 3 creep in the fixes.

### The structural finding

The maintainability pass noticed that **runtime selection acts on a promote verdict automatically.** ADR-027 Phase 2 says there's no automatic promotion until E8 and E7 pass: the ledger *recommends*, and a person approves. That gap predates this PR, and it's what turns X1, X2, X3, X4 and X6 from "the ledger records a bad verdict" into "the wrong composition runs". Enforcing recommend-only selection, with an explicit human approval, closes the runtime impact of all of them at once. It's also what the ADR already requires.

### Recommended next pass
1. **Recommend-only selection, as ADR-027 Phase 2 requires.**
   * A verdict never changes the running composition by itself. `agentic ledger approve SIGNATURE COMPOSITION` records a person's approval, a separate record citing the verdict, and only an approved, valid, unexpired promote is selected.
   * Without an approval, selection uses the default plus the ledger's evidence as today, with no promoted shortcut.
2. **Derived verdicts and a configured judge.**
   * The ledger recomputes a verdict's outcome from the cited trials under the plan's rule, and refuses a mismatch.
   * The cited trials must meet the plan's sample size.
   * Judges come from an allowlist in configuration, which is an outside item; an unlisted judge's verdict is recorded but never counted.
   * Verdict ids are assigned by the ledger.
3. **Errors.**
   * "Errored" covers an allowlist only: 429, 5xx and 529, connection and timeout errors, 401/402/403 and other pauses, tool-input-required, and cancellation. Everything else counts against the composition.
   * The error map routes `RubyLLM::Error` through its HTTP status.
   * A health breaker takes a composition out of selection after k consecutive errored attempts of one type, promoted or not.
   * Truncation fails the live task too (N2).
   * `Retry-After` is honoured (N3).
   * `max_errors` gets a small fractional default (N4).
4. **Identity.**
   * Replace `ContentIdentity` with the simpler file-bytes design (R2-M3): user-owned source files plus the constant values they use, plus each gem's name and version.
   * No depth limit.
   * An unknown host is its own value, never a wildcard (X3).
   * The reported model and library versions join re-proof (X4).
5. **X6:** an evaluation never overrides a judge's verdict, and manifest and plan files count only when the ledger already holds the plan.

**Process note:** two rounds in, each fix round closed what was named and left or created something adjacent. The evidence system's attack surface is wide. Recommend-only selection (1) shrinks it more than any single fix, which is why it comes first.

---

## Third pass (2026-12-29, against 80c2e5c..dc52785, under ADR-027's Phase 1 threat model)

**Method:** three reviewers (untrusted input; semantics and operator mistakes; identity, maintainability and scope), with findings classified against the threat model now in ADR-027. Hostile in-process code is recorded as Phase 2. The notes are in `adr-027-phase-1/third-pass/`. The second fix pass's 31 regression specs were verified by the lead to fail on b5473aa by assertion, and `bin/ci-local` passes on four Rubies (1,848 examples).

**Verdict: still not mergeable, but the shape of the problem is now clear.** Two reviewers independently found the same blocker.

### Blockers (Phase 1 classes)

| # | Class | Finding |
|---|---|---|
| T1 = U1 = R3-B1 (semantics) | untrusted and operator | **Scores and the breaker still change the running composition with no approval.** Recommend-only closed the verdict path, but `pick_by_score` and the breaker still switch. One untrusted-triggered 400 retires the default for good, and an untried, unjudged candidate runs from then on. With no judges and no approval, `trial --fold` switches production. Three pauses or timeouts bench an approved composition, and an unapproved one runs. This conflicts with ADR-027 ("a person approves any change to the default composition"); ADR-025's integration test asserts the opposite |
| T2 = R3-B2 | untrusted | **An errored trial drops its task from the verdict.** A candidate that times out on the task it would lose turns an inconclusive into a valid promote (p 0.125 → 0.031) |
| T3 = R3-B3 = R3-M3 | operator mistake | **No floors on the rules of proof.** `alpha: 1, min_gain: 0` with identical versions gives a valid, approvable promote; so do 1 task, an underpowered run, and `max_errors: 0.9`. A one-field judge entry admits many judges. ADR-027 says Phase 1 refuses these |
| T4 = R3-B1 (maintainability) | operator change | **`path:` gems, `git:` gems and `gemspec` projects are identified by gem name and version only.** Edited code keeps its id, evidence and approval |

### Major
* **U3, planted trial journals:** an agent can write forged trial journals into its workspace, under any extension, that `ledger fold` accepts as judged.
* **U4, model output as the verdict:** a scorer that echoes model output lets that output become the verdict, because the last stdout line is parsed before the exit status.
* **U2 and semantics M2/M3, the breaker:**
  * pauses count toward it;
  * it never closes on its own (no cooldown or probe);
  * it's ordered by fold time, not by when the attempts happened;
  * strict alternation of error types never trips it.
* **Semantics M1, environmental errors charged to the composition:** when raised outside Faraday, `ENOSPC`, `EMFILE`, `Timeout::Error` from user code, `ECONNRESET`, `SocketError`, SSL errors, 408, 425 and 499, and a captive-portal HTML page are all charged.
* **m4 and semantics, matching by name:** errors are matched by the last segment of the class name, so user and library classes are misfiled.
* **Semantics M4–M6 and U5/U9, operator messaging:**
  * nothing explains why verdicts don't count when no judges are configured;
  * an approval is silently dropped by a newer verdict;
  * `approve` takes no verdict id.
* **R3-M1 and R3-M2, identity:** constant scope bleeds across files, and `const_get` and top-level helpers are invisible.
* **U6:** a journal line that can't be encoded loses its outcome fields.
* **U7 and U10:** a macOS Unicode-normalization workspace bypass, and no workspace check on the library path.

**Minor:**
* array constants are dropped;
* `reset-breaker` accepts an unknown composition;
* dead code;
* the breaker isn't recorded in ADR-027;
* wording fixes;
* `Retry-After` caps and 503s;
* the clock stepping back voids a verdict;
* N5–N7 unchanged.

**Phase 2 (recorded, not blocking):**
* in-process `approve(by:)` and `reset_breaker(by:)` use a self-asserted identity;
* the `judges` and `breaker_threshold` settings can be rewritten in-process;
* the runtime journal is written in-process.

### Held
* **Injected output stays inert:** newlines, fake `trial_record` lines and JSON-looking text stay inside one escaped line, and `finish_reason` can't be spoofed.
* **Foreign and conflicting records:** foreign trial ids and plans the ledger doesn't hold are ignored, and conflicting refolds are recorded.
* **Run artifacts:** an agent can't write `.jsonl`, and the symlink and `..` checks hold.
* **Hosts and verdicts:** an unknown host is its own value, and verdicts come only from the operator.
* **Errors:** Faraday-wrapped network errors are errored, and 4xx are failures. `max_errors` 0.05 works.
* **Plan timing:** an honest fast run can't hit the same-millisecond refusal.
* **Migration:** it holds both ways against real 0.5.0.
* **Identity:** stable on Ruby 3.3–4.1 and across paths, with no autoload side effects, and Prism is gone.
* **Code:** one outcome rule, one verdict rule, one identity module, and a correct registry lock.
* **Speed:** identity hashing is 2–10× cheaper without Prism.

### The decision this pass forces

The remaining blockers trace to one question: **may anything change the running composition without a person, before E7 passes?** ADR-027 says no, and ADR-025's loop says yes. Options:
* **A. Default-or-approved only until E7 passes.** Selection runs the approved promotion, if one is valid, unexpired, matches the current identity and is healthy; otherwise it runs the default. Scores and the breaker produce *recommendations and alerts*, never switches. If the breaker holds back an approved composition, selection falls back to the default, never to an unapproved candidate. ADR-025's auto-switching becomes something E7 must earn. This closes T1 and the runtime impact of U2, U3 and the breaker findings.
* **B. Automatic switching on judged evidence only,** with a minimum count of judged runs, amending ADR-027. Untrusted input still influences which runs fail, so this is weaker.

Recommended: **A**, plus T2–T4 and the majors. In particular:
* derived verdicts treat missing trials as worst-case for the candidate;
* floors from configuration, and power recorded in the plan;
* the runner registers run and trial ids in the ledger before running;
* the judge's verdict on a separate channel;
* identity hashes every loaded user file, treating only gems installed under `Gem.path` as libraries;
* errors classified by ancestry, plus environmental mappings;
* a breaker with a cooldown and a probe, counting any errored type and ordered by attempt time;
* operator messaging.

### Third fix pass (2026-12-29)

The maintainer chose option A. Each fix has a spec in `spec/regression/adr_027_third_pass_spec.rb` that failed before it by assertion, except where noted. The reviewers' reproductions are kept in `adr-027-phase-1/third-pass/repro/`.

| Finding | Fix | Commit |
|---|---|---|
| T1, U2, U5, M2, M3, M6 | Selection runs the approved composition or the default; score picks and retirement are removed, and a stored agent can't get around it. The breaker counts any error type but no pauses, orders by attempt time and closes after a cooldown. An approval ends only when its verdict expires or a later verdict on the same candidate disagrees | 1d9115a |
| T2 | A verdict cites its errored trials, and must hold with each of them against its outcome. The runner and the ledger use one function | 1dd3a14 |
| T3, M4, M5, U9 | `proof_limits` in configuration, checked when a verdict is recorded. Judge entries must pin the judge. The ledger commands say why a verdict doesn't count, and `approve --verdict` names the one read | 1d9115a, 1dd3a14 |
| U3 | The runner registers its schedule in the ledger before it starts and closes it after. Only those trials can be judged | 1dd3a14 |
| U4 | A scorer's verdict is its exit status or a file, never stdout | 37fc3ef |
| M1, m2, m4 (errors) | Full class names; machine and network faults are recognized by ancestry where they are caught; 408, 425 and 499 are mapped | 37fc3ef |
| U6, U7, U10 | Journal lines keep their fields through bad bytes; paths compare by normalized Unicode; journaled runs check the workspace on the library path | 37fc3ef |
| T4, R3-M1, R3-M2, m1, m9 | Only installed gems are named by version; names are looked up per file; top-level methods are followed | 4ad0646 |

**Not taken: hashing every loaded user file** (the alternative for R3-M1 and R3-M2). An identity would then depend on what else the process had loaded, so a trial and the runtime would give one composition two ids, and an approval would never apply. Names built at run time stay invisible, and are documented.

**Found while fixing:** a constant holding a table of lambdas made the identity recurse without end, and two lambdas in one file read through such a constant shared an identity (both 4ad0646).

**Found by the rehearsal of E8 stage B (#170):** a candidate that added, dropped or renamed a capability could never win a valid verdict, because each version's trials landed in a different slot; and a trial folded before its run was registered became a false conflict (both d02a609).

**Found by a last review of the pass itself, and fixed:** a revoked approval came back when a later verdict promoted again; an old-contract scorer that pretty-printed its fail and exited 0 scored a pass; following any name that matched a loaded top-level method made an identity depend on what was loaded; a run that died left its trial ids open; and `min_tasks` trusted the plan's own count.

**Left open, none blocking:**
* U8, a hard link to a record inside the workspace;
* Gemini's 400 for an unsupported location still counts as the composition's failure outside a trial;
* a clock stepped back during a run voids its verdict (it fails safe);
* a `Retry-After` above the cap is still waited for, at the cap;
* N6 and N7: `back_up_legacy` re-reads the ledger on every write, and replay is quadratic.
* a top-level helper called without parentheses is invisible to the identity (documented);
* `.architecture/experiments/e2/score.rb` still speaks the old scorer contract. Its hash is part of experiments 001 and 002's records, so it is left as it was: port it before running that suite again.

### E8 stage B, first acceptance run (2026-12-29, at 73764cc)

Run by a separate session with cases this branch's authors haven't seen (#170). **Not a pass: four of five rules held, and the totals rule failed.** No wrong promotion, no misattributed attempt, 24 of 24 sound cases let through. It ran with `min_tasks: 1`, so the default 30-task floor wasn't exercised by it (the specs do). Fixed since:
* a scored trial that wasn't one its run registered looked unjudged; it is now set aside, with the reason and the judge's result, in its own count;
* `summary.json` and the printed result could say promote where the ledger's verdict was invalid; they now carry the ledger's verdict, or say no ledger checked them. `verdict.json`'s `statistics` had the same contradiction;
* a part that failed to load mid-run ended the whole paid run with no summary; it failed that trial instead.

**Second run, at 2a102fe:** all 60 cases passed on every rule. An extra check, written down before the run, then found a **wrong promotion**, so Phase 1 wasn't accepted. The last fix above caused it: a version whose part failed to load was charged with losses, so the other won a tie by default. The rule is now general: a trial that sent nothing wasn't a test, so it is errored, never a loss, on either side. Checking for other routes to the same fault found one, which this review had listed as not blocking: a captive portal's HTML page on a 200, seen by one version's provider only, made a tie a valid promote. A reply RubyLLM can't read is now errored too.

**Third run, at ed66fd2:** all 60 cases passed again, and one wrong promotion was left: an untyped error object on a 200, which RubyLLM turns into a 400 of its own making, was charged as a loss. Closing faults one at a time had failed twice, so the maintainer decided the general rule (2026-12-30): **only a trial where the model gave a usable reply can be won or lost.** It is an allowlist of what the model itself can do wrong, so a cause nobody thought of is missing, not lost.

**Fourth run, at 036a1cd: passed.** All five rules hold on the 60 cases, and no extra check gave a wrong recommendation. One item, not blocking: a refusal reached the trial record as a plain error, so it was missing instead of lost. Fixed after the run, with each of the model's own failures now tested from the provider's reply to the trial record.

## Fourth pass (2026-12-30, against dc52785..4534093)

**Method:** three reviewers on isolated copies (untrusted input; evidence and operator mistakes; identity, maintainability and scope), after E8 stage B passed. Notes and reproductions: `adr-027-phase-1/fourth-pass/`. **Verdict of all three: not mergeable yet.** None found a way for planted evidence to win a verdict.

Every fix has a spec in `spec/regression/adr_027_fourth_pass_spec.rb` that failed on 4534093. The reviewers also showed that twelve third-pass fixes could be reverted with the suite green. Each of 53 fixes from both passes was then reverted on its own: a spec catches 52, and the last turned out to be code nothing needed, now deleted.

| Finding | Severity | Fix |
|---|---|---|
| A reply the provider aborted on a 200 (finish reason `error`, `abort`, a cancelled Response, a blocked Gemini prompt) was a loss, enough for a valid wrong promote | blocker | A trial's finish reason goes through an allowlist too |
| An edit to a class in a table of handlers, or behind an instance constant, kept its identity and approval | blocker | A constant stands for the file that defines it. Its value counts too, for plain data in the implementation's own file |
| One failed call ended an approval for good (found twice): it named the model asked for, not the one that answers | blocker | The last model is read from answers only |
| The live prompt repeated the instructions under "Background", and no tool was in the identity (found twice) | major | Instructions are sent once, the identity is digested from the agent itself, and tools are part of it |
| A stored agent ran another task's instructions (`store: true`) | major | It is reused only when what it is told matches; its store may not be in a workspace |
| A scorer's leftover child could hold it past its timeout or rewrite its verdict | major | The scorer's process group ends with it |
| One unscored answer voided a reject; without a ledger it was a loss | major | It is missing, like an errored trial |
| The identity depended on whether an autoloaded constant had loaded, or on a cache | major | Definitions and values only from what is sure to be loaded and frozen |
| Procs with no source shared one identity; ordinary constants crashed registration | major | The first are refused; the second no longer recorded by value |
| A reject recorded after the clock stepped back didn't end the approval | major | The ledger's own order decides |
| "In force" for approvals that can't run | major | `approve` refuses parts assembly has no place for; the runner prints the slot, and a matrix may name it |
| Copies of a prompt counted as tasks; a trial's rate limits held back production; two Gemini models couldn't be compared | major | Refused; left out of the breaker; the model is part of a request's hash |
| Minor: replaced approvals returned, a reject's worst case, a model that changed mid-run, percent values, dates in the future, deep nesting, docs | minor | Fixed |

**Simplified:** the constant-value walk, the lookup through enclosing modules, and the backtrace check for unreadable replies are gone.

**Left open, none blocking:**
* a live task wraps its input in `Task#build_prompt`, which a trial doesn't send and the identity doesn't cover (documented);
* a scorer that runs a candidate's code as this user can be attacked by code that leaves its process group: contain it;
* a run killed with SIGKILL stays open, so trials planted under its ids would count as judged if someone folds them; no verdict follows;
* taking a judge off the list and putting it back changes which verdicts count;
* running a proof again until it promotes finds chance winners (26% in 20 runs of two equal versions at 40 tasks). `ledger approve` says how many verdicts there were;
* `answered` repeats `!errored` on a trial record.

### E8 stage B, final run (2026-12-30, at df7594d): passed

All five rules hold, with no wrong recommendation in 22 extra checks. Two small changes since: registration warns when a lambda uses local variables from around it, naming them (the final run made one factory's lambda with two rates, and they shared an identity, as documented); and a spec's URL pattern escapes its dots (CodeQL).

**Tried and removed (c8f2a0e):** skipping a top-level method when the code's own class has one of that name. It hid edits to a helper the class really calls, since the text can't say which of the two a call reaches; the confirming run caught it. So the third reviewer's last item stays open, on the safe side: an unrelated file that defines a top-level method with the name of a class's own can change the class's identity, which costs a re-proof.
