# Review 2 of ADR-027 Phase 1 (PR #174 @ d54003f): evidence semantics, cost and migration

**Reviewers:** Jamie Chen (AI Agent Domain Expert) and Jordan Lee (AI Performance Specialist)
**Target:** `phase1/record-keeping` @ d54003f. The fix pass is 6d24609..d54003f.
**Method:**
- The branch was copied to `scratchpad/r2/branch`, and the pre-fix code (6d24609, the first review's code) to `scratchpad/r2/prefix`. The published `agentic` 0.5.0 gem was installed from rubygems into `scratchpad/r2/gem05/home`.
- Every HTTP call was stubbed with WebMock, with fake keys only. Specs ran with `< /dev/null`.
- **Repro specs:** `r2/branch/spec/review2/{classes,selection,max_errors,truncation_resume,content_filter}_spec.rb` and `r2/{branch,prefix}/spec/review2_ra_spec.rb`.
- **Scripts:** `r2/{drive,refold,forget,fold05,replay05,bounds,map,adr009,rounds,assembly_bench,ledger_bench_v1}.rb`.
- **First review's benches** are reused from `scratchpad/bench/`. All paths here are under `/private/tmp/claude-501/s/522662625965/scratchpad/`.

**Verdict:** B3 holds for what it targeted: an outage no longer moves scores. But it moved the line too far. **The rule "anything not on a four-item list moves no score" means a composition that is deterministically broken is never charged, so it is never retired and never displaced, even when promoted.** That is a new blocker, the mirror image of B3.

There is also a gap in truncation semantics. The live orchestrator still treats a truncated reply as success, which defeats `--resume`.

M1 (one retry layer) holds, but it now ignores `Retry-After`. `max_errors: 0` makes verdicts fragile in practice. Migration against real 0.5.0 behaves as the CHANGELOG says.

---

## Blocker

### N1. A composition that always errors is never charged, so it keeps being picked, and stays promoted
**Where:**
- `lib/agentic/outcome.rb:33`, `:65-81`: only `COMPOSITION_ERRORS` fail; everything else is `errored`.
- `lib/agentic/ruby_llm_error_map.rb:33`: any `RubyLLM::Error` subclass not listed becomes `:server`. `http_kind`, which maps 404 and 422, is reached only for raw Faraday errors.
- `lib/agentic/evidence_composition_strategy.rb:205`: only `failures` retire a candidate.
- `:132`: a promote is used without looking at health.

**Scenario:** the provider retires the model. RubyLLM printed *"OpenAI model gpt-4o-mini is deprecated and shuts down on 2027-01-14"* during our own 0.5 runs. Every request then returns 404 `model_not_found`. Other cases are a 422 from a gateway, or a capability or tool that raises.

**Measured** (`selection_spec.rb`, `classes_spec.rb`):

| Case | Classified as | HTTP per task | Picks over the next 6–7 runs | Ledger |
|---|---|---|---|---|
| 404 (no prior evidence), candidate model configured | `LlmServerError` → errored, retried | 4 (about 7 s backoff) | **6/6 picks the broken default**, 6/6 `partial_failure`, candidate never tried | `0/0, errored 6`, score 0.50 |
| 3 judged passes, then 404 forever | errored | 4 | **7/7 picks it** ("3/3, scores 0.80"), 31 HTTP calls | `3/3, errored 7` |
| 3 judged passes, then 422 forever | errored | 4 | **7/7 picks it** | `3/3, errored 7` |
| Promoted by a valid verdict, then 404 forever | errored | 4 | **6/6 "promoted by verdict … won 2/2"** | `2/2, errored 6`; stays promoted until expiry |
| `ArgumentError` raised by the composition's agent, every run | errored | 0 | **6/6 picks it** | `0/0, errored 6` |
| Control: 3 passes, then 400 forever | `LlmInvalidRequestError` → failure | 1 | Picks it 4 more times, then switches to the candidate on run 8 | `3/7` |

**Other misfiled classes** (`map.rb`, `content_filter_spec.rb`):

| Error | Rule says | What happens |
|---|---|---|
| `RubyLLM::ToolCallTruncatedError` (tool call cut off by max_tokens) | truncation, so a failure | `LlmServerError`: errored, **retried 4×, paying for 4 full-length generations** |
| `ToolCallParseError`, `UnsupportedAttachmentError`, 409, 404, 422, a 413 not about context | the composition's error | `LlmServerError`: errored, retried 4× |
| Unknown model in RubyLLM's registry (`ModelNotFoundError`) vs the provider's 404 for the same model | the same fact | registry case: **failure**; HTTP 404: **errored** |
| Anthropic `stop_reason: "refusal"`; Gemini SAFETY; Bedrock guardrail (RubyLLM sets `finish_reason :content_filter` and does not raise) | refusal, so a failure | `successful? true`, `content ""`: **completed**, unjudged on the default path; the runner counts it as completed and judges `""`. `ChatTurn#refusal` (`chat_turn.rb:94`) reads only OpenAI bodies |
| `RubyLLM::ConnectionError` (timeout, connection refused) | errored (fine) | typed `LlmServerError`, not timeout or network, in the journal |
| `ArgumentError` inside the LLM client path | n/a | rewrapped as a generic `LlmError` (`retry_handler.rb:72`): the type is lost |
| `ToolRoundLimitError` | failure, "part of identity" | `tool_rounds` is **not** in the composition id. `rounds.rb`: `tool_rounds` 1 and 25 both give `e7e589a95647`. Lowering `AGENTIC_TOOL_ROUNDS` charges failures to an unchanged id |

**Proposed rule:**
1. **Errored only by allowlist**, for causes outside the composition: 429; 5xx, 502–504 and 529; `ConnectionError` and timeouts; 401, 402 and 403, and the other pauses; tool-input-required; cancellation.
2. **Everything else is the composition's failure, unknown causes included** (fail closed):
   - any other 4xx;
   - parse and tool-call errors (`ToolCallTruncatedError` counts as truncated);
   - `finish_reason: content_filter` (a refusal);
   - exceptions from the composition's own code.

   An environmental error misfiled this way hits every candidate alike, so selection stays fair. A real bug becomes retirable.
3. **Make `ToolRoundLimit` a failure only once `tool_rounds` (and `tool_calls`) are in `Composition.settings_of`.**
4. **Add a health breaker separate from scores.** After *k* (say 3) consecutive errored attempts of one composition with the same error type and no success between them, skip it in selection, promoted or not, and log why. It comes back after a cooldown or another candidate's success. This catches "transient" classes that are permanent, such as a 503 for a retired model.
5. **Fix the map:**
   - `RubyLLM::Error` with a response goes through `http_kind`;
   - `ConnectionError#timeout?` maps to timeout, otherwise network;
   - `ToolCallTruncatedError` maps to truncation.

## Major

### N2. The live run still treats a truncated reply as success, so `--resume` leaves stale dependents
**Where:** `plan_orchestrator.rb:772`. `result.successful?` is true for a `max_tokens` reply. Replay (`execution_journal.rb:428`) and the ledger do the right thing; the orchestrator doesn't.

**Repro** (`truncation_resume_spec.rb`): an outline task whose reply is cut off, and an expand task that depends on it.
- **Live run:** `status=completed`, and both tasks ran: expand consumed the half outline.
- **Replay:** 1 completed, 1 failed (`truncated`).
- **`--resume`:** reruns **only the outline**. Expand stays "completed", with output built from the truncated parent.

So the one rule doesn't reach the place that produces outputs and the plan status.

**Suggest:** a truncated reply fails the task in the orchestrator (`TaskFailure` type `truncated`, not retryable), so dependents are skipped. Or, on resume, invalidate the dependents of any re-run task.

### N3. `RetryHandler` ignores `Retry-After`, so any 429 asking for more than about 7 s now always fails the task
**Where:** `retry_handler.rb:75` (backoff of 1, 2 and 4 s; `LlmRateLimitError#retry_after` is parsed and never read). With the `retries_exhausted!` mark, the orchestrator no longer adds its own retries.

**Measured** (`review2_ra_spec.rb`, 429 with `retry-after: 20` until 20 simulated seconds pass):

| Code | Result | HTTP attempts | Simulated wait |
|---|---|---|---|
| branch | `partial_failure` | 4 | 8.2 s |
| pre-fix | `completed` | 12 | 23.1 s |

Rate-limited tiers commonly send `Retry-After` of 20–60 s.

**Suggest:** sleep `max(backoff, retry_after)`, capped (say 60 s), and count it against the attempt budget.

### N4. `max_errors: 0` invalidates a paid verdict on one transient error, and the runner never retries
**Where:**
- `trials/matrix.rb:183-184` (default 0.0);
- `runner.rb:371`, `:395` (`rate > limit`);
- `trials/subject.rb:139` (`max_retries = 0`, no `RetryHandler`).

**Measured** (`max_errors_spec.rb`; 20 tasks; the candidate is right on all of them and the current on half):

| Run | Verdict |
|---|---|
| No errors | `promote`, valid, p = 0.002 |
| One 429 in 40 requests | **`inconclusive`, invalid** ("ended in an error … above 0.0%: c01 1/20"); the test said promote |
| One 429 in 200 requests (5 reps) | **invalid** (c02 1/100) |
| One 429 in 40, `max_errors: 0.05` | promote, valid |

With N requests and a transient-error rate r, P(valid) = (1−r)^N. For N = 200: 82% at r = 0.1%, 37% at 0.5%, and 13% at 1%.

**Suggest:** re-run errored cells at the end of the run as recorded make-up trials that count against the budget, then apply the threshold. Or default to about 2–5%, and invalidate only when errors are unbalanced across arms.

## Minor

### N5. Pre-fix format-2 trials keep their old classification, and nothing shows the user
Re-folding works as designed:
- A pre-fix ledger with 4 × 429 trials (`failed, "no answer"`, 0/4) re-folded with d54003f gives **4 conflicts**. The trial is kept, and `fold` changed 0 trials.
- The conflict fields are `composition_id, claimed_composition_id, error_type, errored`. The id changed because host is now part of it.
- So the stale 0/4 is **orphaned**: no runtime composition matches it, and selection is unaffected.

Two gaps:
1. **`ledger show` hides the problem.** It prints `56e35c537821 0.17 won 0/4` above the line "Nothing in this ledger was judged", and doesn't mention the 4 conflicts.
2. **`forget` is a trap here.** `forget` + refold restores nothing: the trials stay forgotten. Only `reset` + refold reclassifies them (`errored 4`, `forget.rb`).

It's unreleased, so no CHANGELOG entry is strictly needed. Still, `ledger show` should list conflicts, and the review notes should say that branch-era ledgers need `reset`.

If a pre-fix trial's composition had no host (`host_for` returns nil), its id would *not* change, and the old 429 failures would still count.

### N6. Every ledger write re-parses the whole file, doubling fold cost
**Where:** `composition_ledger.rb:471-474`. `back_up_legacy` runs `JSON.parse(File.read(@path))` on every `update` whenever no `.v1` exists, which is every ledger created on 0.6.

**Measured** (`bench/ledger_bench.rb`):

| Trials | branch fold | pre-fix fold | branch, with a `.v1` present |
|---|---|---|---|
| 10k | 0.051 s | 0.026 s | 0.025 s |
| 100k | 0.58 s | 0.32 s | 0.32 s |

The same holds for no-op refolds.

**Suggest:** check whether the file is legacy on the `data` already read.

### N7. Replay is still quadratic (m4 from the first review, not addressed)
**Where:** `execution_journal.rb:414`.

| Attempts | branch | pre-fix | main (first review) |
|---|---|---|---|
| 8k | 1.11 s | 1.09 s | 0.18 s |
| 32k | 17.3 s | 17.0 s | 2.34 s |

### N8. Rollback edges
- **A `cp` instead of `mv` leaves a stale backup.** If a user restores 0.5 by `cp ledger.json.v1 ledger.json`, the next upgrade keeps the old `.v1` (2 runs), while the newer 0.5 tally (3 runs) exists only under `legacy` (`w05_cp`). The CHANGELOG says `mv`, but it doesn't say why.
- **0.5 counts branch journals as wins.** 0.5's `ledger fold` of a branch-written journal counts it as a win under the branch id (`7c83919b07fc won 1/1`), truncated replies included. This is expected rollback semantics, but undocumented.
- **0.5 journals give content-blind ids.** Folding 0.5 journals on the branch adds unjudged trials under an id (`027f6cbc3bce`) computed from a composition with no content hashes. No runtime produces that id.

### N9. Per-assembly cost
Two full ledger parses per task, as before.

| | branch | pre-fix |
|---|---|---|
| 10k trials | 11.8 ms/task | 10.7 ms |
| 100k trials | 161 ms/task | 147 ms |
| No ledger | 0.70 ms | 0.04–0.05 ms |

**Prism hashing** is paid once at `register`, never per assembly:
- 0.06–0.20 ms per capability, warm;
- registering all 8 standard capabilities takes 56 ms, against 33 ms pre-fix: +23 ms per process, for the cold Prism parse.

Both are negligible next to LLM latency.

---

## What held

- **M1 on the default path.** A persistent 429, 500, 503, 404, 422, 413, Faraday timeout, `Net::ReadTimeout` or refused connection costs **exactly 4 HTTP attempts and 6.0–8.2 s of backoff** (all `retry_handler` sleeps, with 0 orchestrator sleeps), with `on_failure` both `skip_dependents` and `continue`. The first review measured 16 attempts and about 32 s.
  - **429 then 200:** 2 HTTP attempts, 1.2 s, one `task_succeeded` with `llm_attempts [error, ok]`.
  - **429, 429, 200:** 3 attempts, and cost journaled once (0.00006) in the journal, replay and ledger.
- **ADR-009** (`adr009.rb`): auth, invalid-request, refusal, parse, tool-round and tool-input errors get 1 attempt and are never retried. Auth and tool-input pause.
- **The exhausted mark costs no legitimate retries.** The orchestrator only ever retried errors whose own `retryable?` is true, plus the literal type list `["TimeoutError"]`. Non-LLM errors (`ArgumentError` and the like) give `retryable nil`, exactly as before.
- **B3 for outages.** 429, 5xx, timeouts, network errors and 401 give `errored 1, runs 0, failures 0` and move no score. 401 pauses. A 400 is charged (1/1 failure).
- **Classification agrees across the journal, replay, the ledger and the runner** (`Outcome.classify` and `Subject::Attempt` give the same answers for truncated, composition-error and errored), except the orchestrator (N2) and the misfiled classes (N1).
- **M4 bounds at the edges** (`bounds.rb`): the bounds are strict, and every combination did what the rule says.

  | Current | Candidate | Test outcome | Result |
  |---|---|---|---|
  | exactly 90% | 100% | promote | **valid** |
  | 90.0001% | 100% | promote | invalid (both at the ceiling) |
  | 90% | 90% | — | not bounded |
  | exactly 10% | 0% | reject | **valid** |
  | 9.99% | 0% | reject | invalid (both at the floor) |
  | 100% | 40% | reject for harm | valid |
  | 100% | 85% | reject, p 0.2 | invalid |
  | 0% | 60% | promote | valid |
  | ceiling | floor | either direction | valid |

  The harm test uses `p <= alpha`, the same as `Statistics.decide`.
- **Migration against real 0.5.0.**
  - The branch on a 0.5 ledger: the first write creates `ledger.json.v1`, byte-identical to the 0.5 file. The old data is kept under `legacy` and not counted. `ledger show` says so and points at reset. 0.5 journals fold.
  - **0.5 on the format-2 file:** it warns "damaged … choosing without evidence" and "Could not fold". The run completes and leaves the file unchanged. `ledger show` raises `LedgerDamagedError`, as the CHANGELOG says.
  - **0.5 after `mv ledger.json.v1 ledger.json`:** it works, and shows the old promoted composition and 3/3. Re-upgrading writes a fresh `.v1` with the newer data.
  - 0.5 replays branch journals (1 completed).
  - The branch's `ledger reset` warns about legacy evidence and the `.v1`, and refuses on non-interactive input.
