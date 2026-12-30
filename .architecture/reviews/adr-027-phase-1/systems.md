# PR #174 (ADR-027 Phase 1): adversarial review, Systems (Alex Rivera) + Agent Systems (Taylor Kim)

Branch `phase1/record-keeping` at 07dec32. Suite on a scratch copy: 1765 examples, 0 failures.
Reproductions (all run in the scratch copy, no network, no keys):

- `/private/tmp/claude-501/s/522662625965/scratchpad/agentic/spec/review_systems_spec.rb` (R1–R7)
- `/private/tmp/claude-501/s/522662625965/scratchpad/agentic/spec/review_runner_spec.rb` (R8, R9)
- `/private/tmp/claude-501/s/522662625965/scratchpad/repro/r1_verdicts.rb`, `r10_hash.rb`, `r_uses.rb`, `r_resume.rb`, `r_retry.rb`

## Blockers

### B1. `record_verdict` accepts a promote that rests on nothing
`lib/agentic/composition_ledger.rb:224-238`. The only checks are "trials held by the ledger" and "plan created before the first held trial". As a result:
- `trials: []` passes both checks (`held.size == trials.size == 0`, `first` is nil). The verdict is recorded `valid: true` and promotes.
- `validity: {}` means it never expires (`Verdict#expired?` returns false when `expires_at` is nil).
- `plan: {"created_at" => "2000-01-01T00:00:00Z"}` is taken at face value. No plan record or sha256 is checked against anything, so the plan can be backdated. The spec helper `promote!` in `spec/support/ledger_helpers.rb` does exactly this.
- Nobody checks that the trials belong to `verdict.signature`, to `current` or `candidate`, or that any of them were judged (`passed` non-nil).

Repro, `r1_verdicts.rb`:
```
R1 zero-trial promote: valid=true reasons=[] expired?=false
R1 standing.promoted_id="deadbeef0000"
```
Repro, spec R4: two unjudged trials, one of them from another slot (`other:slot`). They back a valid promote, and `EvidenceCompositionStrategy#choose` then picks the candidate with reason "promoted". ADR-027 points 4 and 8 say promotion needs a verdict resting on trials, under a plan fixed beforehand. Today it needs only a hand-built `Verdict` object passed through a public API. ADR-027's Stage B gate is "no wrong promotion", and this is a wrong promotion.

Fix:
- refuse or invalidate a verdict with no trials, with no `expires_at`, or with trials outside its signature or its current/candidate ids;
- refuse one whose candidate's trials are all unjudged;
- store the plan as its own record, keyed by sha256, and check the verdict's reference against it.

### B2. A newer reject (or inconclusive) doesn't supersede an older promote
`lib/agentic/composition_ledger.rb:107-109`: `verdicts.reverse.find { |v| v.promotes?(now) }` skips every non-promote. When a composition is re-proved (ADR-027 point 5: "re-proved on any change") and the new verdict says reject, the old promote still wins until it expires.

Repro, `r1_verdicts.rb`:
```
R2 verdicts=["promote", "reject"] latest=reject promoted_id="deadbeef0000"
```
Fix: take the latest valid, unexpired verdict per candidate (or per current/candidate pair), and promote only if that verdict says promote.

### B3. Selection crashes when the promoted candidate has no trials in the slot
`lib/agentic/evidence_composition_strategy.rb:121`: `standing[promoted.id].record` is called on nil. A promote whose candidate has no trials under the signature therefore raises NoMethodError inside `AssemblingAgentProvider#get_agent_for_task`. Two ways to get there: B1 (zero trials), or trials recorded under another signature. Agent assembly then fails for every task in that slot.

Repro, spec R3: `expect { strategy.choose(...) }.to raise_error(NoMethodError, /record/)` passes. A ledger file can stop all assembly for a slot, and `standing_for` only guards against `LedgerDamagedError`.

## Majors

### M1. Failures move scores with no verdict source; unjudged successes never do
`lib/agentic/composition_ledger.rb:369-386`: any `task_failed` becomes `passed: false, verdict_source: "no answer"`, while a `task_succeeded` with no judge is unjudged. The runtime folds at `plan_completed` with no evaluation. So the runtime ledger only ever collects failures, and those include infrastructure and human-required failures.
- Spec R6: 20 completed runs plus one `LlmRateLimitError` give `runs=1, successes=0, failures=1, unjudged=20`, a score of 1/3. That's below `retire_below` 0.34, so the default composition is retired in favour of an untried variant.
- `r_retry.rb`: one persistent 429 produces 4 task attempts, which are 4 failure trials for the composition.
- `r_resume.rb`: a 401 that pauses the task for a human (ADR-023) is recorded as a failure trial of composition `3652ee5dc0ef`. The task is waiting, not failed. After a cross-process resume, the successful run has a new task id, so nothing links it to the paused attempt.

ADR-027 point 1 says "a run with no verdict source is recorded as unjudged and doesn't move any score". Fix: only these should count as failures with no verdict source: truncation, and errors attributable to the composition. Treat these as unjudged, or as not a run at all: retryable transport errors (`retryable == true`), and intervention errors (`requires_intervention?` types, `task_awaiting_human`).

### M2. An attempt with no `agent_built` inherits the previous attempt's composition
`lib/agentic/execution_journal.rb:398,403`: `builds[task_id]` is never cleared after an outcome line. There are two real paths with no fresh `agent_built`:
- `resolve_agent` raises: `PlanOrchestrator#execute_task_in_slot` rescues the error and calls `after_task_failure` without `after_agent_build`;
- a provider returns a non-`Agent`, or an agent without `assembly`.

The orchestrator retry fires again, the agent build fails, and the failure is charged to the last composition that was built. The `Attempt#build` doc says "nil for agents assembly didn't pick".

Repro, spec R5: `attempts.map { build[:composition_id] } == [a.id, a.id]` and `lookup[a.id].failures == 2`. ADR-027 Stage B says "any misattributed attempt blocks Phase 2". Fix: clear `builds[task_id]` when an outcome line consumes it, or key the build to a `task_started` line.

### M3. Runner verdicts and runtime assembly never share a composition id or signature
Compare `lib/agentic/assembling_agent_provider.rb:60-69` with `lib/agentic/trials/assembly.rb:96`:
- The runtime hashes `instructions` as `digest(JSON[spec.name, spec.description, spec.instructions])`, and its parts are capabilities only.
- The trial hashes the joined instruction text and adds fragment/block parts.

Spec R8 builds the closest possible runtime twin of a verdict matrix: same role, model, provider, temperature and instructions.
```
trial composition ids=["4e4cbe22315d", "6a7375f0d06e"] verdict candidate=4e4cbe22315d
runtime candidate ids=["e4ecb7a71823", "548a665cc7a5"]
```
The trial runner is the only producer of verdicts. Since none of its candidate ids can appear among runtime candidates, the `promoted` branch of `EvidenceCompositionStrategy#choose` can only be reached through a hand-built verdict, which is B1. ADR-027 point 5 ("one verdict per shipped composition") has no path to the shipped composition. Either define one canonical "what the model sees" hash used by both, or document that Phase 1 verdicts don't reach selection, and make the strategy ignore promotions until they can.

### M4. Composition identity is incomplete for common capability shapes
`lib/agentic/agent_capability_registry.rb:34-60` (`content_hash`, `implementation_code`):
- A lambda that delegates (`->(i) { Svc.call(i) }`) hashes only its own iseq. Changing `Svc.call` keeps the hash, so the predecessor's evidence carries over. Repro `r10_hash.rb`: `hash unchanged=true, now returns {answer: "v2, entirely different behaviour"}`.
- `AgentCapabilityRegistry#compose` wraps `compose_fn` in a fixed lambda, so `compose_fn` never enters the hash. Re-composing with a different `compose_fn` under the same name and version is not refused, and the behaviour is silently replaced. Spec R7: same hash, and `execute` now returns `{out: "B"}`.
- A composed capability's dependencies' content hashes aren't in its hash either, so a dependency that changes across processes keeps the composed capability's evidence.
- Class implementations hash only methods defined on the class itself (`instance_methods(false)`), so inherited and module behaviour is ignored. Repro: `implementation_code(Tool) == "Tool"` for `Tool < Base`. An object implementation hashes to its class name only.

ADR-027 point 2 says "a capability's spec and implementation source"; point 7 says "a replaced part inherits its predecessor's record" must not happen. At minimum, `compose` should hash `compose_fn` plus the dependencies' content hashes, and the limits should be documented on `register`.

### M5. "One retry layer" isn't achieved: still 16 HTTP attempts per task
`lib/agentic/llm_client.rb:101-115` (`RetryHandler`, default `max_retries: 3`, `lib/agentic/retry_handler.rb:31`) runs nested inside the `PlanOrchestrator` task retry (default `max_retries: 3`, `lib/agentic/plan_orchestrator.rb:52`). This PR turned RubyLLM's retries off and turned RetryHandler on for the default `fail_on_error: false` path; before, that path returned `LlmResponse.error` without retrying (see `git show origin/main:lib/agentic/llm_client.rb`, `with_retry`). The multiplication is unchanged; only the layer moved.

Repro `r_retry.rb`: persistent 429, default path, `AssemblingAgentProvider`, journaled:
```
PR:   http_attempts=16 task_attempts=4 journaled_llm_attempts=16
main: http_attempts=16 task_attempts=4 journaled_llm_attempts=0
```
The journaling (ADR-027 point 6) is a real improvement. But ADR-027 states the #164 problem as "16 HTTP attempts" and the fix as "RetryHandler is the only layer". Combined with M1, each storm writes 4 failure trials. Either make the orchestrator skip retrying failures RetryHandler already retried, or set one of the two layers to 0 by default.

### M6. Host and judge changes don't invalidate a promotion
- `Composition.settings_of` (`lib/agentic/composition.rb:69-74`) leaves out the API base or host.
- `EvidenceCompositionStrategy` never reads `verdict.model` or `verdict.judge`.

ADR-027 point 5 says a verdict must be re-proved on a change to "the model, the host, the judge or the use". Model and parts are covered through the id, but moving `api_base_url` to another host, or changing the judge, leaves a promote in force. The `uses` limit isn't enforced either; repro `r_uses.rb`: `validity uses: 0 -> promotes?=true`.

## Minors

- m1. `lib/agentic/trials/runner.rb:174`: two runs without `--out` in the same second share `trials/<suite>-<stamp>/`. The second run overwrites the first's `plan.json`, `manifest.json`, `summary.json` and `verdict.json`, so the first verdict's plan reference no longer has a file. Spec R9: same dir, and the manifest's `run_id` is now the second run's. Use `@run_id` in the directory name.
- m2. ADR-027 point 8 ("a plan is its own record") is only half done. The ledger keeps `verdict.plan` (sha256 and created_at) but no plan record, so a verdict's plan can't be verified from the ledger (feeds B1).
- m3. `attempt_fields` (`lib/agentic/execution_journal.rb`, `@agents.delete(task_id)`) records only the last `LlmClient#complete` call of a task. A task that makes several calls journals the retries of the last one only; ADR-027 point 6 says every attempt.
- m4. `CompositionLedger#trial_record` trusts the journal's `composition_id` over the recomputed id. Old (0.5) journals therefore store `compositions[old_id]` with a value whose `.id` differs from its key. This is harmless today because old ids are never candidates, but it means `Entry#composition.id != Entry#composition_id`.
- m5. The CHANGELOG doesn't mention that `CompositionLedger.new(min_runs:)` was removed. It now raises `ArgumentError: unknown keyword: :min_runs`. `folded?` is mentioned.
- m6. `record_verdict` calls `Time.iso8601` on the verdict's `plan["created_at"]`, which comes from the caller. A malformed value raises ArgumentError inside the locked `update`. Nothing is written, but the error isn't a ledger error.

## ADR-023 (intervention as journal state): checked, sound apart from M1
- A two-process repro (`r_resume.rb`, real `AssemblingAgentProvider`, `LlmClient` and RubyLLM, with the endpoint stubbed by WebMock) works:
  - process 1 gets a 401 and ends with status `awaiting_human`, 1 HTTP call (auth is not retried) and 1 open question;
  - process 2 replays, `--answer`s the task and resumes. It ends with status `completed`: the answer is journaled, the paused task is restored and rerun, and its dependent runs.
  - `pending`, `human_answers`, `awaiting_human`, `restore_completed_tasks` (which matches on description) and `restore_declined_tasks` read fields this PR didn't change.
  - `state.compositions` has no remaining readers in `lib/`.
- Stable-id dedupe: only the trial runner passes an explicit `id:`. Runtime lines get UUIDs, and old lines get a content hash that includes `at` (ms), so pauses, answers and re-pauses are never collapsed. The existing intervention, pause and declined specs pass.
- The new "line is not an object" damage branch fires only on JSON scalars, which earlier code would have crashed on.
- The only ADR-023 conflict is M1: a paused attempt is journaled as a `task_failed` outcome and charged to the composition as a failure.

## ADR-009 (task failure handling): checked
- Now retried on the default path: timeout, rate-limit, server and network errors, with backoff of about 1, 2 and 4 s plus jitter. This is new behaviour on `fail_on_error: false`, and the CHANGELOG notes it under "one retry layer".
- Never retried, at both layers:
  - `ToolInputRequiredError`, re-raised untouched in `RetryHandler#with_retry`, `LlmClient#attempt` and `#without_retry`;
  - auth errors (`retryable? false`, 1 HTTP call in `r_resume.rb`);
  - `ToolRoundLimitError`; refusals and parse errors, which have no `retryable?` and aren't on the list.
- Refusals still come back as `LlmResponse.refusal` when `fail_on_error` is false (`with_retry` rescue).
- `ToolDeniedError` is raised outside `LlmClient` (file generation), so it is unaffected.
- `on_failure: :continue` and `PlanOrchestrator#retry?` are unchanged.
- The conflict is M5: two retry layers still multiply, so there are 16 HTTP attempts per task.

## Checked and found sound
- Composition id is deterministic. A journal round trip (Symbol keys, nested `reasoning: {effort: :high}`) recomputes the same id (`r10_hash.rb`).
- Settings cover `max_tokens`, `temperature`, `protocol` and `provider_options`, which include `top_p`, the penalties and `additional_options`.
- Late evaluation re-scores; a fold without a verdict source never un-judges (E8 case 4). Repeated folds are idempotent by attempt id.
- A retry keeps the failure before it (E8 case 3), and each attempt is a separate trial. The orchestrator rebuilds and journals `agent_built` on each task retry (`r_retry.rb`: 4 attempts, each with its own `llm_attempts`).
- A byte-identical duplicate line is counted and charged once (E8 case 10). Trial ids are prefixed with the run id.
- An invalid verdict becomes `inconclusive` and keeps `test_outcome`; `Verdict.from_h` round-trips it.
- Truncation is never completed or passed, on both the journal and the runner path.
- A legacy format-1 ledger is kept under `legacy`, never counted, and cleared by `reset`. Re-folding old journals counts their successes as unjudged.
- Registering the same content again is a no-op, and different content under the same name and version is refused (for spec and direct-code changes).
- Requested and attached parts are recorded separately, with `parts_mismatch` set.
