# PR #174 adversarial security review (Morgan Taylor, AI Security Specialist)

Target: `phase1/record-keeping` at 07dec32. I ran the reproductions in a scratch copy at
`/private/tmp/claude-501/s/522662625965/scratchpad/agentic`:
- `spec/security_review_spec.rb` (A1–A4, B1–B3, C1, C2, D1)
- `spec/security_extra_spec.rb` (C3, F1, G1)
- `spec/security_e1_spec.rb` (E1)

Run each with `bundle exec rspec <file> < /dev/null`. None of them make network calls or read environment keys. They all pass, which means each attack works.

Scope note: ADR-027 point 10 defers enforcement for the runtime journal to Phase 2. Below, I treat "a process with arbitrary write access" as Phase 2. I mark as Phase 1 defects only two kinds of finding: those reachable through the honest path, and those reachable through the runtime's own writers (workspace artifacts) or the ledger's public API.

## Blocker

### X1. A newer `reject` (or `inconclusive`) does not revoke an older `promote`
- **Where:** `lib/agentic/composition_ledger.rb:107-109` (`Standing#promotion`: `verdicts.reverse.find { |v| v.promotes?(now) }`)
- **Scenario:** composition B is promoted. Point 5 says to re-prove it when the judge, host or use changes. None of those change the composition id, and here the re-proof says `reject`. `promotion` skips the reject and returns the older promote, so B stays promoted and selected (`evidence_composition_strategy.rb:119-121`) until the old verdict expires (90 days by default). This is a wrong promotion through the honest path, which Stage B forbids.
- **Repro (A3):** `A3 verdicts=["promote", "reject"] promoted_id="fd4368afe794"`
- **Fix:** For each candidate, the latest unexpired verdict decides. Promote only when that verdict is a valid promote. A later reject or inconclusive on the same candidate clears it.

## Major

### X2. `record_verdict` accepts verdicts that rest on nothing, or on other compositions' trials
- **Where:** `lib/agentic/composition_ledger.rb:224-238`
- **Scenarios:**
  - **(A1)** `trials: []` plus a self-declared `plan.created_at` in the past gives a **valid promote**, even though the candidate's own record is 0/1. With `held.size == 0`, both checks pass trivially. Output: `A1 valid=true reasons=[] promoted_id=6207c56ceecd record=0/1`
  - **(A2)** A verdict whose only cited trial belongs to a third composition, in another signature, promotes in `other:slot`. Output: `A2 valid=true promoted in other:slot = fd4368afe794 (cited trial is c4be07f95827 in writer:text_generation)`
  - **(A4)** `decided_at` and `validity` are supplied by the caller. A promote with `decided_at: "9999-..."` and no `expires_at` never expires and outranks every later verdict. Output: `A4 promoted_id=fd4368afe794 ... expired?=false`
  - **The plan-timing check (point 8)** compares against `verdict.plan["created_at"]`, which comes from the same caller. No stored plan backs it.
  - **(E1, consequence)** A promote for a candidate with no trials in the slot crashes selection for every run in that slot. `evidence_composition_strategy.rb:121` calls `standing[promoted.id].record` on nil. Output: `E1 NoMethodError: undefined method 'record' for nil`
- **Fix:**
  - Refuse, or mark invalid, a verdict when:
    - it cites no trials;
    - any cited trial's `composition_id` is not `current` or `candidate`;
    - any cited trial's `signature` differs from the verdict's;
    - the candidate has no cited trials;
    - `validity.expires_at` is missing.
  - Set `decided_at` inside `record_verdict`, not from the caller.
  - Guard `standing[promoted.id]` against nil.

### X3. Workspace artifacts can overwrite `ledger.json` and the journal (#175, now tested and confirmed)
- **Where:**
  - `lib/agentic/workspace.rb:393-403`: writes `File.join(@path, name)` and never checks for protected paths. `.json` is allowed (`:51`).
  - `lib/agentic/cli.rb:1473-1484`: `--workspace` is never compared with the `--journal` or ledger paths.
  - Writers that reach it: `capabilities/file_generation_capability.rb:161`, with the default `verify: true`.
- **Scenarios:**
  - **(C1)** If the workspace holds `ledger.json`, for example `--workspace ~/.agentic` or a project-local `AGENTIC_AGENT_STORE_PATH`, an artifact named `ledger.json` that carries a forged verdict promotes any composition. It passes the JSON verification. Output: `C1 promoted_id after artifact write="c4be07f95827"`
  - **(C3)** Suppose `--workspace . --journal run.json`. An artifact `run.json` rewrites the journal mid-run, and the journal keeps appending. At `plan_completed` the runtime folds the rewritten file, including a forged `trial_record`. A real failure becomes a pass. This works with `verify: true`. Output: `C3 record=1/1 (the real run failed)`
- **Fix (option 1 in #175, cheap):** Refuse to start when the realpath of the journal, the ledger or the agent store is inside the workspace's realpath. Also make `Workspace` refuse to write those exact paths, and refuse to write through a symlink (`File::NOFOLLOW`, or a realpath check).

### X4. Re-folding a journal that reuses an attempt id replaces a recorded trial, not just its verdict
- **Where:** `lib/agentic/composition_ledger.rb:207-213` (`data["trials"][attempt.id] = record` whenever it differs)
- **Scenario (B1):** A failure is folded. Then a second journal is folded, for example with `agentic ledger fold edited.json`; any file name works. It reuses the failure's outcome id and carries a `task_succeeded` and a `trial_record`. The failure is replaced outright: its event, `composition_id`, task and cost all change. This is exactly what point 7 forbids ("A keeps its failure"). Output: `B1 before=0/1 after=1/1 trial_ids=["8576c531-..."] source=trial judge`
- **Fix:**
  - When an id already exists, the fields that identify the trial must not change: `event`, `composition_id`, `task_id`, `plan_id`, `started_at` and `journal`. Treat a change as a conflict and refuse it or record it as damage.
  - Only the verdict fields (`passed`, `failed` and `verdict_source`) may be re-scored.

### X5. `CapabilityConflictError` and the content hash miss changes in behaviour, so changed code inherits evidence
- **Where:** `lib/agentic/agent_capability_registry.rb:33-50`
  - Only `instance_methods(false)` and `private_instance_methods(false)` are hashed.
  - Rule bodies are reduced to their keys (`:34`).
- **Scenario (D1):** Any of these leaves the content hash the same:
  - a changed superclass or included-module method;
  - a changed singleton method;
  - a changed constant value (a prompt kept in a constant);
  - a changed rule lambda body.

  The same hash means the same composition id, so the changed implementation inherits the old trials and any promotion, across processes. It also registers in-process without a conflict. Output:
  ```
  D1 superclass change: no CapabilityConflictError; hash same=true
  D1 constant value change: same code=true
  D1 rule body change: same hash=true
  ```
  The code comments only document closures.
- **Fix:**
  - Hash the instruction sequences of the class's ancestors up to the first core or gem class, its singleton methods, and the rule lambdas.
  - Treat referenced constants as unknown: either hash their values when they are plain data, or document that a capability must not read mutable constants.
  - At minimum, state the limit in the ADR and the code. Stage B's sound twins could then include a capability that is changed through its base class.

## Minor

### X6. `trial_record` lines are trusted in any journal, and an evaluation report overrides the trial judge
- **Where:**
  - `composition_ledger.rb:405-412`: any `trial_record` with `scored: true` counts as the "trial judge" for the matching `task_id`.
  - `:196`: `journal_verdicts.merge(evaluation_verdicts)` lets the evaluation win.
- **Scenarios:**
  - **(B2)** One appended line turns an unjudged runtime completion into a pass. Output: `B2 record=1/1 unjudged=0 source=trial judge`
  - **(F1)** The judge, an outside item, says fail. A caller-supplied evaluation in the same fold says pass, and pass wins. Output: `F1 judge said fail; record=1/1 source=evaluation`
- **Fix:**
  - Accept `trial_record` verdicts only for attempts built with `chosen_by: "trial"` whose `plan_id` equals the trial id.
  - Let the trial judge take precedence, or record both and mark the conflict.
  - The full fix (the journal out of reach) is Phase 2.

### X7. The ledger trusts the journal's claimed `composition_id`
- **Where:** `composition_ledger.rb:355-356` (`build[:composition_id] || composition.id`; `compositions[id] ||=` keeps the first seen)
- **Scenario (G1):** An `agent_built` line claims the promoted composition's id but carries a different composition. Its outcome is counted under the promoted id. Output: `G1 trial counted under 314995799ed6 (promoted=314995799ed6); ran 6207c56ceecd`
- **Note:** Ids are 48 bits, so a self-improving agent with a GPU could search for a second preimage of a promoted id in hours. Today nothing would catch it.
- **Fix:**
  - Recompute `Composition.from_h(...).id` and refuse a mismatch.
  - Refuse a stored composition whose content differs under the same id.
  - Consider a longer id.

### X8. The plan hash is self-certifying, and nothing checks it
- **Where:**
  - `analysis_plan.rb:35-41`: `read` compares the file with its own embedded hash.
  - `AnalysisPlan.read` has no caller in `lib`.
- **Scenario (C2):** Edit `plan.json` after the run (`min_gain` 0.10 to 0.0, `alpha` 0.05 to 0.5) and rewrite it with `#write`. `read` accepts it. Output: `C2 read ok: min_gain=0.0 alpha=0.5`
- **Fix:** Have `read` take an `expected_sha256:` (the verdict's or the ledger's), and record the plan's reference in the ledger when the run starts. Then the point 8 check rests on a time the ledger stored, not on a value the verdict declares.

### X9. Conflicting lines under one id are dropped silently
- **Where:** `execution_journal.rb:381` (`next if seen[entry[:id]]`)
- **Scenario (B3):** A different event carrying an id that was already seen drops a later `task_failed` without reporting damage. Output: `B3 attempts=0 failed_task_ids=[] ledger_trials=0`
- **Fix:** Drop a line only when it repeats the earlier one exactly. A different line under the same id goes into `state.damage`, and `:strict` raises.

### X10. Reusing a trial-runner output directory overwrites earlier runs' records
- **Where:** `trials/runner.rb:174, 177, 178, 195, 197`
  - `plan.json`, `manifest.json`, `summary.json` and `verdict.json` are written with `File.write` and no existence check.
  - The default directory has no random suffix, so two runs of a suite in the same second share it.
- **Scenario:** a reused `--out`. The first run's verdict in the ledger then points to a plan that has been overwritten, so the authoritative records and the restore copy are lost.
- **Fix:** Refuse an existing non-empty `dir`, or put `run_id` in the default directory name.

## Attacked and found sound
- **Secrets:**
  - `llm_attempts` (`llm_client.rb:134-140`) records only the attempt number, outcome, error class name, model and cost. `@last_turn` is reset before each attempt (`:148`), so a failed attempt never inherits the previous turn's cost.
  - `RetryHandler` logs now go through `safe_message` or the sanitizer.
  - The composition's `settings` record `provider_options`, which are request-body parameters, not headers.
  - The trial record's `host` is `api_base` and holds no key.
  - I found no API keys or headers written anywhere.
- **One retry layer:** `max_retries = 0` is set after the user's `ruby_llm` blocks (`agentic.rb:136`), so a user block can't turn RubyLLM's retries back on.
- **Injection:**
  - New fields (finish_reason, model names, composition parts, reason, llm_attempts) reach disk only through `JSON.generate`, and newlines are escaped, so model output can't inject journal lines.
  - No new YAML loads, shell calls or `JSON.parse(create_additions)`.
  - Trial journal file names come from a sanitized `run_id`.
  - `Verdict.from_h` keeps only the known members.
- **Verdict invariants:**
  - The `Verdict` constructor forces any invalid verdict to `inconclusive`, and a non-boolean `valid` counts as invalid.
  - An expired verdict reads as `unknown` and doesn't promote.
- **Truncation:** a truncated reply is always recorded as failed in the ledger, whatever any verdict source says (`composition_ledger.rb:376-377`). RubyLLM 2.2.3 normalizes `finish_reason` to `:max_tokens`.
- **Run-prefix ids:** the `run_id` holds the suite name, a UTC second and 24 random bits. Accidental collision is negligible.
- **Version reuse across processes:** different content under a reused name and version gets a different hash, so a new composition id and no inherited evidence, except for the gaps in X5.
- **Ledger writes:** an exclusive flock plus temp-file rename with fsync. I found no TOCTOU between read and write within one `update`.
- **Legacy (format 1) ledgers** are kept and never counted.
- **The judge (pre-existing):** a separate process with a bare environment in a scratch directory, and scorer hashes are taken at the start.
