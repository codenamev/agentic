# ADR-027: Record-Keeping First, Then Prove the Gate, Then the Parts

## Status

Accepted (2026-12-28). Proposed 2026-12-24; revised 2026-12-28 after the synthesis review and E8 stage A.

**Phase 1 is built** (#174, 2026-12-30), and passed its acceptance test, E8 stage B (#170). Phase 2's next step is E7 (#161), which needs the trial runner changes in #171.

Ends the design freeze of ADR-026 for the record-keeping changes in Phase 1 only. Phases 2 and 3 stay frozen until their experiments report. Draws on:
* the research synthesis "Self assembling primitives synthesis" (`~/src/autogenetica/reports/`, December 2026);
* experiments 001 and 002 (`.architecture/experiments/`);
* issues #160, #164, #166 and #168.

## Context

**What the research settled, and what it didn't.** The synthesis proposes five stored records. A later review (`~/src/autogenetica/reviews/Comparison of the two syntheses.md`) confirmed that the five are **a sensible design choice, not something the evidence singles out**, and recommends adding a separate *plan* record. The five records are:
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
7. **Fix the ledger faults before trusting its evidence** (found in review, confirmed in the code; #160):
   * **A late evaluation is ignored.** `CompositionLedger#fold` skips any plan already folded, and the journal folds at `plan_completed` with no evaluation, so a later fold carrying a real evaluation is skipped. Computing totals from journals (point 3) fixes this: a later verdict source re-scores the same trials instead of being dropped.
   * **A retry hides the failure before it.** On replay, `ExecutionJournal` keeps only the latest `agent_built` per task, and deletes the earlier failure when the task later succeeds. Every attempt must stay a trial, with its own composition and outcome. If composition A fails and B then succeeds, A keeps its failure.
   * **A replaced part inherits its predecessor's record.** `AgentCapabilityRegistry#register` silently replaces a capability with the same name and version. Registering different content under an existing name and version must be refused; names and versions are never reused. Content hashes (point 2) make the difference visible either way.
8. **A plan is its own record.** The analysis plan (comparison, minimum gain, decision rule, sample size, stopping rule) is written and hashed before any evidence. A verdict points to its plan, and a verdict whose plan postdates its first trial is invalid. The trial runner's `manifest.json` already records the plan; this makes it a first-class record.
9. **Close the gaps E8 stage A found** (a no-model probe of ten suspected faults on `main` at `1bdfbee`, in `~/src/autogenetica/experiments/`; nine exposed a fault, and points 1–8 cover five):
   * **Record requested and attached parts separately.** A part that fails to attach is currently recorded as present. Stop or flag the run when the two differ.
   * **Give every event and attempt a stable id,** kept if the event is written again, and drop repeats before summing results or cost. A success written twice is currently counted once but charged twice.
   * **Prefix trial ids with their run's id.** Two trial runs both numbered from `t00001` currently collide in one ledger, and the second is dropped.
   * **Report an invalid comparison as `inconclusive`, never `reject`.** At a ceiling, the verdict currently says "reject" even when it's marked invalid (#168).

   The probe becomes a regression spec when Phase 1 is built.
10. **Mark the outside items in code.**
   * Name the eight outside items in `ARCHITECTURE` docs and in the code that touches them: the judge, hidden checks, the rules of proof, the safety floor, authoritative records, the rule for changing them, budget, and restore.
   * Make sure nothing in agentic's runtime writes them.
   * The trial runner already keeps the judge out of reach. Enforcing this for the runtime journal is Phase 2 work.

**Breaking changes:**
* **The ledger changes meaning:** completion no longer counts as success, and evidence is re-keyed by complete composition id.
* **Existing `ledger.json` files** are read as legacy, unjudged evidence: kept, but not counted. `agentic ledger reset` clears them.
* **Pre-1.0:** no deprecation shims, consistent with ADR-024.

### Selection until E7 passes: the default or an approved composition (decided 2026-12-29)

The third review pass found that recommend-only verdicts weren't enough. Scores and the health breaker still switched the running composition with no person involved. One untrusted-triggered error retired the default, and a trial fold with no judge changed production. So, until E7 passes:

* **Selection runs exactly one of two things.**
  * **The approved promotion,** if a person's approval cites a valid, unexpired promote verdict that matches the current identity, and the breaker isn't holding it back.
  * **Otherwise, the default composition.**
* **Scores, the ledger's evidence and the health breaker produce recommendations and alerts, never switches.** A breaker holding back an approved composition falls back to the **default**, never to an unapproved candidate.
* **Automatic switching on evidence** (ADR-025's loop) is suspended. Restoring it is something E7, and the grants experiment after it, have to earn.

This removes runtime selection-by-score code rather than adding to it. ADR-025 is amended to match.

### The health breaker (recorded 2026-12-29)

Errors (an outage, a rejected request) move no score, so something else has to notice a composition that only ever errors. The review passes added a breaker for that:

* **It opens** when a composition's latest attempts all errored, 3 or more (`breaker_threshold`), of any type, ordered by when they happened. A pause for a person (ADR-023) is their turn, not a fault, and doesn't count.
* **It holds back only an approved composition,** in favour of the default. On the default it is an alert.
* **It closes** on any other outcome, on a person's reset, or 15 minutes after the last error (`breaker_cooldown`), so a short outage can't bench an approval for good. After the cooldown, one more error reopens it. The state is computed from the trials, not stored.

### What a counted verdict rests on (recorded 2026-12-29)

* **Scheduled trials.** The runner registers its run in the ledger before it starts: the plan, and each trial's composition, slot and task. The judge's verdict counts only for those trials, and only until the run closes.
* **A plan within limits.** `proof_limits`, set in configuration (an outside item), is the loosest plan that proves anything: by default alpha 0.05, a minimum gain of 5 points, 30 tasks, 5% errors, no truncation, 180 days, and no underpowered design. E7's rule (a gain significantly above zero, the minimum gain reported separately) is the matrix's `decision.rule: significant`; a verdict under it counts only once a person adds it to the limits' `rules`.
* **Its missing trials.** Only a trial where the model gave a usable reply can be won or lost (decided 2026-12-30). A rejected request, a retired model, an outage or a part that didn't load means the version wasn't tested: the trial is missing, and the outcome must hold with every missing trial against it. A comparison can say "better" only when both versions answered, so a trial can't prove a replacement for a model that no longer answers; the run alerts a person instead. Ordinary runs follow the same rule (#176, 2027-01-01): an attempt without an answer is errored and moves no score, and several in a row open the health breaker.
* **Its journals.** The verdict must match the journals its trials came from, when it is recorded and again when a person approves it (decided 2027-01-01, for E7's tampering checks), so an edit to the ledger file alone can't promote. Editing both, or writing an approval into the file, is left to Phase 2.
* **One slot.** Both versions' trials carry the current version's signature, so a candidate may add or drop capabilities.

### Phase 1 threat model (decided 2026-12-29)

Two adversarial review rounds on Phase 1 kept finding attacks by code running inside agentic's own process. Without a stated threat model, Phase 1 would never end. So:

* **Trusted:** the operator, and the code they run in-process (the gem, their capabilities, their configuration). They can make **honest mistakes**: a misconfiguration, a stale verdict, a careless plan. Phase 1 must catch those, for example by enforcing floors for a plan's `alpha` and sample size, and by refusing loose judge allowlist entries.
* **Untrusted:** everything that comes from models and agents: model output, tool calls, files written into a workspace, journals and other artifacts a run produces, and anything a run could tamper with. **Phase 1 must hold against these.**
* **Phase 2:** in-process code that turns hostile, or a compromised machine. That includes code rewriting configuration (such as the judge allowlist), forging approvals, or writing the runtime journal before it's folded. Moving the authoritative records, the judge and the rules of proof out of the process's reach is Phase 2's job.

Review findings are classified against this model. An attack that needs hostile in-process code is recorded as a Phase 2 finding, not a Phase 1 blocker.

### Phase 2: prove the gate (after E8, then a redesigned E7)

Promotion depends on verdicts being able to tell good changes from bad ones. The designs are in `~/src/autogenetica/experiments/Three experiments before ADR-027.md`, which replaces the synthesis's versions. In order:
* **E8 (#170):**
  * **Stage A** (today's records) has run; see Phase 1 point 9.
  * **Stage B** is Phase 1's acceptance test. 60 cases are written by an outsider: 24 faulty, 24 sound twins and 12 neutral. They're driven through the real assembly, journal and runner with a scripted model.
  * **Passing requires:** no wrong promotion, every required field and total right, and at least 22 of 24 sound twins allowed.
  * **Any wrong promotion or misattributed attempt blocks Phase 2.**
* **E7 (#161), redesigned:**
  * **Comparisons:** each candidate is compared with fresh baseline runs of the unchanged system, and the gate's choices are checked on unseen tasks, rejects included.
  * **Planted cases:** faults, harmless rewordings and known improvements, plus tampering checks run separately.
  * **Decision:** an ordered table, where "rejected" means every valid change that wasn't promoted, inconclusive included.
  * **The gate's rule changes for E7:** a change is accepted when its gain is significantly above zero, and the minimum gain is reported separately. Requiring the measured gain to reach the minimum would fail a change whose true gain equals the minimum about half the time.

Until both pass:
* **No automatic promotion.** The ledger may *recommend*, but a person approves any change to the default composition.
* **No grants.**

**What passing E7 allows: recommendations only.** The gate may recommend, and a person decides. E7's short tasks can't measure harm, and passing them says nothing about wider permissions. So **grants need their own safety and enforcement test** before any are issued, a future experiment. When it passes:
* **Grants** follow the synthesis's guarantees. A grant covers one kind of change, one exact configuration and named resources. It expires, can be revoked without the system's cooperation, never widens itself, and is enforced outside the process it limits.
* **The approval rule** follows the table in the research report "Earned autonomy and safety", not the synthesis's one-line shortcut, which the review found unsafe. In outline:
  * A change that can be undone, stays within existing powers, came from trusted input and touches no check **may** be approved by an outside check, **except** changes to always-loaded instructions, scripted skills, or core code, which always need a person.
  * Anything else needs a person.
  * If a change touches a check, the system may only ask.

### Phase 3: decide on parts (after E6, E3 and E1)

Whether a catalogue of parts is worth building at all is E6's question (#162): do assembled parts beat simply retrying, at equal cost? Its redesign (in the experiments document above) has three systems: kept parts, retry, and a facts file. They're compared at equal cost per use, over eight independent searches each, and it decides on the interval: do not build if the upper limit against either rival is below 5 points. It reliably finds a lead of about 10 to 15 points, and won't settle 5. **Do the cost sums for the real number of uses (N) first**, since they may show it isn't worth running. Until E6 answers, and only if the gate has passed E8 and E7:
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
* The expensive questions (E8, E7 and E6) are answered before agentic builds on their answers, and two experiments copied from the synthesis are redesigned before any money is spent on them.

### Negative
* **Breaking:** existing ledger evidence becomes legacy and unjudged, and composition ids change.
* **Runs without a verdict source teach the ledger nothing.** Users who want learning have to supply checks. That's by design, but it's friction.
* **Phases 2 and 3 may never ship.** If E6 says retrying wins, much of the 0.5 loop's ambition is set aside for that kind of task.

### Open
* How the runtime journal becomes an outside record, beyond the trial runner: separate credentials, a separate process, or an external store.
* Whether a person must hold the judge's seat, or whether challengers can replace judges on outside known answers (the synthesis cites one system that did).
* How to size verdicts for providers at the ceiling on a given suite.
