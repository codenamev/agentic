# ADR-027: Record-Keeping First, Then Prove the Gate, Then the Parts

## Status

Proposed (2026-12-24)

Ends the design freeze of ADR-026 for the record-keeping changes in Phase 1 only. Phases 2 and 3 stay frozen until their experiments report. Draws on:
* the research synthesis "Self assembling primitives synthesis" (`~/src/autogenetica/reports/`, December 2026);
* experiments 001 and 002 (`.architecture/experiments/`);
* issues #160, #164, #166 and #168.

## Context

**What the research settled, and what it didn't.** The synthesis reduces self-assembling primitives to five stored records:
* **part:** fixed content with a stated promise;
* **composition:** exactly what ran together, and where;
* **trial:** one run of one composition on one task;
* **verdict:** a dated judgement on a planned comparison, with an expiry;
* **grant:** a narrow, expiring permission.

A *seed* is provisional. *Niche* and *lineage* are views computed from the records, and *diversity* is something to measure, never a goal. *Population* is rejected. Eight things must stay outside the system's control:
1. the judge;
2. the hidden checks;
3. the rules of proof;
4. the safety floor;
5. the authoritative records;
6. the rule for changing any of these;
7. the budget;
8. a restore copy.

Its own summary: **record-keeping is settled; whether part-level knowledge pays is not.** No study tested these records together, and in one matched-budget study simply retrying beat evolving the software around the model.

**What agentic's own evidence shows:**
* **Capability versions never reach the model** on the default path. Only capability names go into the system message (#160). Two compositions that differ only in a version send identical requests.
* **Success means "didn't crash".** The ledger counts a completed task as a success unless an evaluation says otherwise, and nothing passes one (#160).
* **Selection can lock in.** At an 80% default success rate, there's a 75% chance no alternative is ever tried (#160).
* **Hidden retries:** one call can make up to 16 HTTP attempts, and only the last is journaled (#164).
* **Truncation hid as completion.** In experiment 001, a reasoning model cut off by `max_tokens` was recorded as "completed". The candidate's −25-point "effect" was entirely truncation (#166, fixed in #167; experiment 002).
* **There's no universal verdict size.** On the same suite, gpt-4o-mini needs about 71 tasks for a 10-point verdict, below ADR-026's 100, while Claude Haiku 5.5 is at the ceiling and can't be sized at all (experiments 001 and 002). The suite, the model and the settings all condition the number.
* **Settings act like parts.** `max_tokens` alone turned "no effect" into "−25 points" (experiment 002).

## Decision

### Phase 1: record-keeping (adopt now)

These changes follow from the settled part of the research and from our own failures. None of them assumes parts compose or that the gate works.

1. **Outcomes are separate, and completing a task is never success.**
   * Every journaled task records `completed`, `passed`, `failed`, `truncated` and `declined` separately, plus `finish_reason`.
   * The ledger counts a success only when a verdict source (a scorer, assertions or an evaluation report) says the task passed.
   * A run with no verdict source is recorded as **unjudged**, and doesn't move any score.
   * This replaces `CompositionLedger#outcome_of`'s default (#160 point 2).
2. **A composition records everything that affected the run.**
   * Its identity covers:
     * each part's name, version and **content hash** (for a capability: its spec and implementation source);
     * where each part is placed;
     * the instructions;
     * the settings (`max_tokens`, temperature, reasoning options, protocol);
     * the requested model.
   * The trial records the model that actually answered. A composition id that omits any of these can't be compared with its parent.
3. **The signature is a label on the trial, not the key to evidence.**
   * Evidence is keyed by composition id.
   * Ledger totals are computed from the journals' trial records, not stored as running increments, so they can always be recomputed and audited.
4. **Verdicts are their own records, separate from ledger totals.**
   * Each verdict records:
     * the plan, fixed before the evidence;
     * the judge's identity and version;
     * the full model identity;
     * the trials it rests on;
     * an outcome: `promote`, `reject` or `inconclusive`;
     * a validity limit and expiry;
     * a `valid` flag.
   * The flag is false when truncation (#167) or a ceiling or floor (#168) makes the comparison meaningless.
   * An expired verdict is **unknown**, not failed.
   * Promotion requires a verdict, never a tally of runs.
5. **A verdict is sized from a pilot, not a constant.**
   * The trial runner's verdict mode, the per-task difference with a sign-flip permutation test, is the method.
   * The number of tasks comes from a pilot on the provider and kind of task in question. The no-pilot planning value is s = 0.39, about 160 tasks for 10 points.
   * By default, one verdict per shipped composition, re-proved on any change to a part, the model, the host, the judge or the use. Per-part verdicts would cost about 6,400 runs a month for 20 parts.
6. **One retry layer, journaled.**
   * RubyLLM's retries are disabled in agentic's context, and `RetryHandler` is the only layer.
   * Each attempt is journaled with its outcome and any cost (#164).
7. **Mark the outside items in code.**
   * Name the eight outside items in `ARCHITECTURE` docs and in the code that touches them: the judge, hidden checks, the rules of proof, the safety floor, authoritative records, the rule for changing them, budget, and restore.
   * Make sure nothing in agentic's runtime writes them.
   * The trial runner already keeps the judge out of reach. Enforcing this for the runtime journal is Phase 2 work.

**Breaking changes:**
* **The ledger changes meaning:** completion no longer counts as success, and evidence is re-keyed by complete composition id.
* **Existing `ledger.json` files** are read as legacy, unjudged evidence: kept, but not counted. `agentic ledger reset` clears them.
* **Pre-1.0:** no deprecation shims, consistent with ADR-024.

### Phase 2: prove the gate (after E7, #161)

Promotion and grants depend on verdicts being able to tell good changes from bad ones. Until E7 shows that accepted candidates outperform rejected ones on tasks the gate never saw, and that planted faults and cheats are stopped:
* **No automatic promotion.** The ledger may *recommend*, but a person approves any change to the default composition.
* **No grants.**

When E7 passes:
* **Grants** follow the synthesis's guarantees. A grant covers one kind of change, one exact configuration and named resources. It expires, can be revoked without the system's cooperation, never widens itself, and is enforced outside the process it limits.
* **The approval rule:**
  * If a change can be undone, stays within existing powers, came from trusted input and touches no check, an outside check may approve it.
  * Otherwise, a person approves it.
  * If it touches a check, the system may only ask.

### Phase 3: decide on parts (after E6, E3 and E1)

Whether a catalogue of parts is worth building at all is E6's question (#162): do assembled parts beat simply retrying, at equal cost? Until E6 answers, and only if the gate has passed E7:
* **Capabilities stay as they are,** inert on the default path (#160). Whether they should reach the model (as content, as a contract, or as tools), and where, is E3's question (#157).
* **Selection and exploration** (#160 point 3): "what to try" will be separated from "what to trust", and the exploration policy replaced. This waits for evidence that there's anything worth exploring, since exploring faster for "didn't crash" is worse than not exploring.
* **Per-part effects** are estimated only if E1 (#156) finds part-level records predict compositions never seen before. Otherwise the whole composition stays the unit of evidence.

If E6 finds that retrying wins, agentic keeps the trial log, the outside judge, a facts file and undo, and drops the parts catalogue for that kind of task. That's the synthesis's kill criterion, adopted here.

### Rejected, or kept out of the primitives
* **Population and diversity as goals:** diversity is measured (joint failure rate), never maximized.
* **Niche as a primitive:** it's a computed view, split only when the split outlasts its own confirmation.
* **The seed** stays provisional until a test supports it (synthesis rank 12).

## Consequences

### Positive
* agentic stops reporting "didn't crash" as success. That was the largest gap between what the 0.5 loop claimed and what it measured.
* Every verdict can be audited and recomputed from journals, and says what it's valid for.
* The expensive questions (E7 and E6) are answered before agentic builds on their answers.

### Negative
* **Breaking:** existing ledger evidence becomes legacy and unjudged, and composition ids change.
* **Runs without a verdict source teach the ledger nothing.** Users who want learning have to supply checks. That's by design, but it's friction.
* **Phases 2 and 3 may never ship.** If E6 says retrying wins, much of the 0.5 loop's ambition is set aside for that kind of task.

### Open
* How the runtime journal becomes an outside record, beyond the trial runner: separate credentials, a separate process, or an external store.
* Whether a person must hold the judge's seat, or whether challengers can replace judges on outside known answers (the synthesis cites one system that did).
* How to size verdicts for providers at the ceiling on a given suite.
