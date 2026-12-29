# ADR-027 Phase 1 (PR #174 @ dc52785): third adversarial review, integrity against untrusted input

**Reviewers:** Morgan Taylor (AI Security Specialist), Alex Rivera (Systems Architect)
**Method:** scratch copy at `/private/tmp/claude-501/s/522662625965/scratchpad/r3/src`, offline, no keys. `spec/regression` passes on the copy (87 examples). Every finding has a reproduction that was run:
* rspec repros: `r3/src/spec/review3/*_spec.rb`, run as `bundle exec rspec spec/review3/<file> < /dev/null`
* scripts: `r3/repro/*.rb`, run from `r3/src` as `bundle exec ruby ../repro/<file> < /dev/null`

Each finding is classified against ADR-027's "Phase 1 threat model".

**Verdict:** the integrity fixes hold against forged records that untrusted input can't name: inert JSON, run-id checks, judge-outranks-evaluation and the host value. Untrusted input still changes **which composition runs**, through one path the recommend-only fix left open: **score-based selection (`pick_by_score`) and the health breaker act with no person involved**. U1 to U4 each reach it from the untrusted side.

---

## Blocker

### U1. One untrusted-triggered failure retires the default composition, and an unapproved one runs from then on
* **Threat-model class:** untrusted
* **Where:**
  * `evidence_composition_strategy.rb:142-143, 231-238`: `pick_by_score`, retire below 0.34
  * `outcome.rb:23-28, 112-113`: every error that isn't on the allowlist is the composition's failure
  * `composition_ledger.rb:707-712`: a failure is a run without any verdict source
* **Scenario:**
  1. Untrusted text reaches a task's request. Here the planner's reply (model output) copies a pasted page into the task description. It could equally be a tool result or a workspace file.
  2. The provider rejects that request with a 400 (`context_length_exceeded`, or a content-policy 400). A `content_filter` finish or an unparseable reply does the same.
  3. The attempt counts as the default composition's failure, so its record is 0/1 and its score 1/3, below the 0.34 retirement line.
  4. Every later run, even with benign input, picks the next candidate. That candidate is never judged at runtime, so its score stays at 0.5 and the default never comes back.
  5. No verdict or approval is involved. ADR-027 Phase 2 says "a person approves any change to the default composition".
* **Repro** (`spec/review3/r_untrusted_retires_default_spec.rb`, real planner, orchestrator, journal and fold; only HTTP is stubbed):
  ```
  run 1: default gpt-4o-mini
  run 2: evidence gpt-4.1-mini -- 9e6a35df0305 lost 0/1; trying 5b3c2e5d8048 (untried)
  run 3: evidence gpt-4.1-mini -- 9e6a35df0305 lost 0/1; picking 5b3c2e5d8048 (0/0, scores 0.50)
  verdicts=0 approvals=0 default=0/1
  ```
* **Note:** `spec/integration/assembly_loop_spec.rb` asserts this behaviour as ADR-025's success test, so the code and ADR-027's rule disagree on purpose. The lead has to choose one of two fixes:
  * **(a) Recommend-only for scores too.** Without an approved promotion, the default runs. Scores and retirement are shown as recommendations, the same way unapproved verdicts are.
  * **(b) Amend ADR-027** to allow score moves among operator-listed candidates. If so, a failure charged without a verdict source must not retire on n = 1: require a minimum number of judged runs.

  U2 and U3 below reach the running composition through this same path.

## Major

### U2. Untrusted pauses or timeouts open the breaker on the approved composition; an untried, unapproved one runs, and the breaker never closes by itself
* **Threat-model class:** untrusted
* **Where:**
  * `evidence_composition_strategy.rb:129-143`: a held composition is removed before the promotion check, then `pick_by_score` runs
  * `composition_ledger.rb:722-729`: the breaker
  * `outcome.rb:41, 49`: `ToolInputRequiredError` and `LlmTimeoutError` are "errored"
* **Scenario:**
  1. An injected instruction makes the model call an approval-gated tool (a `ToolInputRequiredError` pause), or produce output long enough to time out. It does this three times in a row (`breaker_threshold` defaults to 3).
  2. The breaker opens on the **approved** composition. Selection then skips the promotion and picks by score: an untried candidate wins at 0.5 over the retired default.
  3. A success closes the breaker, but the approved composition is no longer selected, so it never succeeds again. It stays held back until `ledger reset-breaker`.
  4. The approval and the verdict still say "valid".
* **Repro** (`spec/review3/r_breaker_revokes_approval_spec.rb`; the journal lines use the shapes from `execution_journal.rb:211-221`):
  ```
  verdict valid=true []
  approved: picks alt (192ac57ba052 promoted by verdict v-3396...: won 8/8)
  after 3 pauses: picks alt2 (192ac57ba052 held back: 3 ToolInputRequiredError in a row; 11fd7df81e7b lost 0/8; trying d78341f2ccf4 (untried))
  approval still recorded: 1; promotion still valid: true
  ```
* **Fix:** a held-back approved composition falls back to the **default**, never to a score pick. Report it as needing a person. A pause (ADR-023) shouldn't count toward the breaker at all: it is a person's turn, not a fault.

### U3. An agent plants a trial journal, or a whole run directory, that `ledger fold` accepts as judged by the trial judge
* **Threat-model class:** untrusted. The precondition is an operator's honest glob fold, plus trial output reachable from the workspace.
* **Where:**
  * `cli.rb:1506-1508`: the guard checks the journal, ledger and agent store, not trial output (the default trial output is `trials/SUITE-TIME` under the current directory)
  * `composition_ledger.rb:751-765`: `trial_run_id` needs only a manifest whose plan sha the ledger holds, plus a matching `plan.json`
  * `composition_ledger.rb:733-744`: any trial id prefixed with the run id is accepted
  * The journal's file extension is never checked, so `.txt` (which `Workspace` allows) works
* **Scenario:**
  1. The operator runs `agentic execute --workspace .` in a project that holds `trials/<run>/`.
  2. Through `Workspace#add_artifact` (with `verify: true`), the agent writes `trials/<run>/trials/<run>-t90001.txt`: 10 forged trials, judged as passed, for a composition it chooses.
  3. The operator later refolds with `agentic ledger fold trials/*/trials/*`. The 10 forged passes go in as "trial judge", with no conflict recorded.
  4. Score selection now runs the agent's composition.
  5. **Variant:** the agent needs no real run directory. It writes its own `evil/manifest.json` and copies a `plan.json` the ledger holds; the trials are accepted.
* **Repro** (`spec/review3/r_planted_trial_spec.rb`, `spec/review3/r_refold_spec.rb` case 5):
  ```
  before: cur -- 192ac57ba052 scores 0.50 (1/2); picking 11fd7df81e7b (2/2, scores 0.75)
  OutsideRecords.check!: accepted
  agent wrote trials/run1/trials/run1-t90001.txt through Workspace#add_artifact (verify: true)
  evil record 10/10 via trial judge; conflicts=0
  after: evil -- ...; picking 596b61d7c998 (10/10, scores 0.92)
  ---
  5 self-made run dir, copied plan + manifest: passed=true
  ```
* **Fix:**
  * Before any trial runs, the runner registers the run in the ledger: its run id, its manifest hash and the trial ids it schedules.
  * `trial_record` lines count only for trial ids that the ledger already expects for that run.
  * Refuse a workspace that contains, or sits inside, a directory holding a `manifest.json` or `plan.json` that the ledger references. At the least, check `trials/` beside the current directory.

### U4. Model output becomes the judge's verdict through the scorer's stdout
* **Threat-model class:** untrusted. The precondition is a scorer that echoes the output, which is a fallible-operator detail.
* **Where:**
  * `trials/judge.rb:122-130`: `JSON.parse(stdout.lines.last)` is read **before** the exit status
  * `runner.rb:254, 261, 283-285`: the judge's `passed` becomes the trial's verdict, which feeds the ledger, scores and derived verdicts
* **Scenario:** a scorer in the documented exit-status mode logs what it checked, and then `exit 1`. When the output's last line is `{"passed": true}`, the trial passes. The same happens with a JSON-mode scorer that prints its verdict and then echoes the output. The candidate under test controls the evidence that judges it.
* **Repro** (`repro/r_scorer_echo.rb`):
  ```
  honest wrong answer:  {"passed" => false, "detail" => "checked output:\nIt is 41.\n"}
  injected wrong answer: {"passed" => true, "detail" => "ok"}
  json-mode, echo after: {"passed" => true}
  ```
* **Fix:** read the verdict from a channel the output can't reach: a file the judge creates in its scratch directory, or file descriptor 3. Alternatively, require exactly one JSON document on stdout and treat anything else as unscored. Don't let JSON override a non-zero exit.

## Minor

| # | Class | Finding | Where | Repro (ran) |
|---|---|---|---|---|
| U5 | operator mistake | **A newer promote of another candidate silently ends an existing approval.** Alt's own latest verdict is still valid, approved and unexpired, but the recommendation moves to alt2, so `promotion` becomes nil. Nothing warns. Selection falls back to scores (U1) | `composition_ledger.rb:151-154, 167-170` | `spec/review3/r_approval_spec.rb`: `promoted now=nil; recommendation=alt2` / `alt's latest verdict is still v1 (valid, approved, unexpired): true` |
| U6 | untrusted-adjacent (provider or proxy body) | **A journal line that can't be encoded drops every outcome field.** The `JSON::GeneratorError` fallback keeps only `id`, `task_id` and `description`. An `LlmServerError` (should be errored) whose message holds non-UTF-8 bytes from a 502 page becomes "the composition's error", and with U1 that retires the default. Cost and model are lost. In a trial journal, the `trial_record` line is lost, so the trial turns unjudged | `execution_journal.rb:256-267` | `repro/r_inject.rb` 2: `keys: [:event, :at, :id, :task_id, :description, :payload_error, :payload_inspect]` / `errored=false failed=true source="the composition's error" cost=nil model=nil` |
| U7 | operator mistake | **Unicode normalization bypasses the guard on macOS.** A workspace path in NFC and a ledger path in NFD, neither existing yet, pass the check; APFS then makes them the same directory. `downcase` doesn't normalize. With the directory already existing, the check refuses | `outside_records.rb:43-68` | `repro/r_guard.rb` 1: `check! accepted` / `ledger now: {"forged": true}; same file: true`; 1b: `refused` |
| U8 | operator mistake (known) | A hard link to the journal inside the workspace is still accepted | `outside_records.rb:28-35` | `r_guard.rb` 2: `check! accepted` |
| U9 | operator mistake | `ledger approve` takes no verdict id. It binds to whichever verdict recommends at that moment, not the one the approver read in `ledger show` | `composition_ledger.rb:382-395`; `cli/ledger_commands.rb:79-85` | code read; U5 shows the recommendation can change between reading and approving |
| U10 | operator mistake | The library path (`Workspace.new` plus journal hooks, as in `docs/WORKSPACE_ARTIFACT_IMPLEMENTATION.md`) has no `OutsideRecords` check; only the CLI checks | `cli.rb:1489` is the only caller | `git grep OutsideRecords -- lib` |
| U11 | (mount points) | A bind mount inside the workspace onto a records directory defeats `realpath`. Not reproduced: macOS, no root | `outside_records.rb:55` | not run |

## What held (from the untrusted side)

* **Inert text in the journal:** newlines, `\r\n`, U+2028, a fake `trial_record` or `task_succeeded` line, and JSON-looking text in `output`, `description` and `error` all stay inside one escaped line. Four writes made four lines, four events and zero damage (`r_inject.rb` 1).
* **`finish_reason` can't be spoofed:** it comes only from provider stats. An `output` hash carrying `finish_reason`, `event` or `passed` keys is nested and ignored; the line's own `finish_reason: max_tokens` still made t2 a failure (`r_inject.rb` 1).
* **`trial_record` checks** (`r_refold_spec.rb`):
  * a `trial_record` in a runtime journal stays unjudged (case 2);
  * a trial id without the run's prefix is ignored (3);
  * a self-made run directory whose plan isn't in the ledger is ignored (4).
* **Re-fold:** a planted copy of a real trial with `passed` flipped leaves the judge's record unchanged, and a conflict is recorded (1).
* **Agents can't reach the runner's journals:** `Workspace` refuses the `.jsonl` extension, so an agent can't overwrite the trial runner's own journals.
* **Workspace symlinks:** `Workspace#validate_write_target` blocks symlinks out of the workspace.
* **`..` in record paths:** the check and the writers expand paths the same lexical way, so a path with `..` through a symlink is judged where it is opened (`r_guard.rb` 3).
* **Unknown host:** it is its own value. A verdict on openai doesn't apply to an unknown-host candidate, and a verdict with no host doesn't apply to an openai one (`r_approval_spec.rb`).
* **Verdicts only from the operator:** verdicts come only from `trial --fold` or `record_verdict`. No untrusted path creates one, and an invalid verdict revokes nothing. Untrusted input can't trigger a verdict to revoke an approval; the remaining ways an approval stops applying are U2 (runtime) and U5 (operator).
* **Plan-before-trial:** forged trials always arrive after the plan by the ledger's clock, but no verdict cites them, because the runner cites only its own ids.
* **Task ids** are generated (`Task.new` with no id), not chosen by the model, so a planner can't collide them.

## Phase 2 (not blockers)

* `CompositionLedger#approve(by:)` and `reset_breaker(by:)` are plain in-process calls, and `by` is self-asserted (`$USER` in the CLI).
* `Agentic.configuration.judges=` and `breaker_threshold=` can be rewritten in-process.
* The runtime journal is written in-process before it's folded (already noted in the ADR).
