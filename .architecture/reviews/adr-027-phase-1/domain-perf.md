# PR #174 (ADR-027 Phase 1): adversarial review, domain and performance

Reviewers: Jamie Chen (AI Agent Domain Expert), Jordan Lee (AI Performance Specialist).
Code: branch `phase1/record-keeping`, copied to `/private/tmp/claude-501/s/522662625965/scratchpad/agentic`. origin/main was extracted with `git archive` to `.../scratchpad/old` for comparisons.
Repro files: `.../scratchpad/agentic/spec/review/{outage,runner_ledger,verdict_edges,promotion}_spec.rb`, `.../scratchpad/bench/{ledger_bench,replay_bench,totals,hash_bench,iseq}.rb`.
Every HTTP call was stubbed with WebMock. No keys and no network.

## Blockers

### B1. Provider outages and auth errors count as composition failures, four times per task. One outage retires the default for good.
- **Where:** `lib/agentic/composition_ledger.rb:383-384` (any non-success outcome is `failed: true, "no answer"`), together with the orchestrator's task retry (`lib/agentic/plan_orchestrator.rb:51-56`, `:863`) and `EvidenceCompositionStrategy` retirement (`lib/agentic/evidence_composition_strategy.rb:168`).
- **Scenario:** a normal `Agentic.run` with a journal, the default ledger, no scorer and one candidate model. The provider returns 429 (or 5xx) for the length of one task. Each orchestrator attempt is a separate journaled attempt, so it becomes a separate ledger trial, and every one is a failure.
- **Repro** (`spec/review/outage_spec.rb`):
  - Persistent 429, 503 or 500: 4 `task_failed` lines, 4 ledger trials, record `0/4`, score 0.167.
  - 401: 1 failure (`0/1`, score 0.333). That is below `retire_below` 0.34, so a missing API key retires the composition. The task also pauses for a human.
  - 429 on run 1, then the provider recovers for runs 2 to 5. Every later run picks the other model: `"9bbedcae181d lost 0/4; picking af35080498fd (0/0, scores 0.50)"`. The ledger ends at A `runs 4, failures 4`, B `runs 0, unjudged 4`.
  - With no verdict source, B can never gain or lose score, so A is never tried again.
  - Totals on ordinary journals (`bench/totals.rb`): a task that hit one rate limit and then succeeded on retry counts on main as 1 success. On this PR it counts as 1 failure and 0 successes.
- **Why it's wrong:**
  - ADR-027 says a run with no answer is never a pass. It does not say it's a failure.
  - A 429, 5xx or 401 is a fact about the account or the provider, not about the composition.
  - On the default path, nothing ever judges a run, so this is the only signal that moves scores. The ledger can only learn "this composition was up during an outage."
  - It is the mirror image of #160 ("success means didn't crash"): failure now means "the provider crashed."
- **Suggest:**
  - Classify `no answer` by cause. Provider or availability errors (rate limit, server, timeout, network, auth) are recorded but excluded from `runs`, like unjudged runs.
  - Keep composition-caused outcomes (invalid request, refusal, truncation, parse error) as failures.
  - At minimum, count only the last orchestrator attempt of a task as a trial outcome when the error was retryable.

## Major

### M1. The trial runner and the ledger disagree on the same trial: truncated or errored runs are "not failed" in one and "failed" in the other.
- **Where:**
  - `lib/agentic/trials/runner.rb:315` writes every non-completed trial as `task_failed`.
  - `composition_ledger.rb:383-384` turns that into `failed: true`.
  - The runner record says `failed: false, scored: false`.
- **Repro** (`spec/review/runner_ledger_spec.rb`, verdict design, `fold: true`, current answers and candidate is cut off):
  - The runner verdict is `inconclusive`, `valid: false` ("cut off by the output limit ... c02 2/2").
  - The ledger holds the candidate at `0/2` (score 0.25, `truncated 2`) and the current at `2/2` (score 0.75).
  - The 503 outage case gives the same ledger result: candidate `0/2`.
- **Why it matters:**
  - This is experiment 001's artifact (a −25 point "effect" that was entirely truncation), now written into the authoritative record next to an invalid verdict that says "can't tell".
  - `agentic ledger show` reports the candidate as having lost.
  - Any Phase 2 reader of scores gets the truncation effect back.
- **Suggest:** one rule for both. Fold trial-runner trials with their runner verdict: `passed`/`failed` from the judge, and no-answer runs excluded from `runs`.

### M2. An outage in one arm of a trial run gives a *valid* reject verdict.
- **Where:**
  - `lib/agentic/trials/statistics.rb:36-40` counts errored runs as not-passed runs.
  - Only truncation (`runner.rb:384`) and bounds (`:409`) invalidate a verdict. Errors don't.
- **Repro** (`spec/review/verdict_edges_spec.rb`, case "outage"): 20 tasks; the current arm passes 85%; the candidate gets 503 on 10 tasks and otherwise answers the same. The result is `rates c01 0.85, c02 0.35, errors c02 10, mean −0.5, p 0.00195, outcome "reject", valid true`.
- **Why it matters:**
  - Truncation makes a verdict invalid, but a provider outage, which is the same kind of artifact, yields a durable, valid reject.
  - The two treatments are inconsistent in exactly the case ADR-027 cares about.
- **Suggest:** add `max_errors` (default 0), mirroring `max_truncation`, or drop errored runs from the pairing and invalidate when the planned sample isn't met.

### M3. The ceiling and floor rule invalidates verdicts it shouldn't: you can't reject a regression from a perfect current, or promote an improvement from a failing one.
- **Where:** `lib/agentic/trials/runner.rb:396-419` (`bounded`, `flag_bounds!`). It flags the verdict if *any* condition is above the ceiling or below the floor.
- **Repro** (`verdict_edges_spec.rb`, 20 tasks, default ceiling 0.9 and floor 0.1):
  - "ceiling-regression": current 100%, candidate 40%, mean −0.6, p 0.00049. The test said reject; the recorded verdict is `inconclusive`, `valid: false`.
  - "floor-improvement": current 0%, candidate 60%, p 0.00049. The test said promote; the recorded verdict is `inconclusive`.
  - "edge-0.9": current 90%, candidate 95%. Invalid because the *candidate* is above 0.9, and the comparison is just as informative.
- **Why it matters:** #168 is about both arms at the ceiling, where the difference is about zero by construction. A one-sided bound only removes one direction. With default 0.9, any suite where the shipped composition passes over 90% (Haiku in experiment 002) can never record a regression.
- **Suggest:**
  - Invalidate only when both arms are on the same bound.
  - When only the current arm is at the ceiling, block promote but allow reject. When only the current arm is at the floor, block reject but allow promote.

### M4. A later valid reject doesn't revoke a promotion.
- **Where:** `lib/agentic/composition_ledger.rb:107-108`. `verdicts.reverse.find { promotes? }` skips newer non-promote verdicts.
- **Repro** (`spec/review/promotion_spec.rb`): a promote verdict for X on 2026-01-01, then a valid reject of X on 2026-06-01. `promoted_id` is still X, so selection still returns X as "promoted".
- **Why it matters:** ADR-027 point 5 says to re-prove on any change (model, host, judge). A re-proof that fails is ignored until the old verdict expires (90 days by default).
- **Suggest:** the latest valid, unexpired verdict *for that candidate* decides. A reject or a valid inconclusive supersedes an older promote.

### M5. The default workflow has no verdict source at all, and nothing says so.
- **Where:**
  - `lib/agentic/execution_journal.rb:231` and `:474` (`fold_into(ledger)` passes no evaluation).
  - `agentic ledger fold` takes no evaluation either (`cli/ledger_commands.rb:55`).
- **Scenario:** a CLI or `Agentic.run` user with `--journal`, which turns the ledger on by default. Every completed run is unjudged. Only failures (see B1) move scores.
- **What the user sees:** `ledger show` prints `won 0/0 (3 unjudged, ...)` and score 0.50. The journal's selection reason reads `picking X (0/0, scores 0.50)`. No log line, and nothing in `execute` output, says the ledger can't learn successes on this path.
- **Repro:** `bench/totals.rb` gives `runs 2, successes 0, failures 2, unjudged 3`. Integration runs 2 to 5 in the outage spec give B `unjudged 4, runs 0`.
- **Suggest:**
  - Warn once per fold when every completed trial is unjudged ("no verdict source: scores move only on failures").
  - Or give the CLI a way to attach one: `ledger fold --evaluation`, or `execute --scorer`.

### M6. "One retry layer" (ADR-027 point 6) isn't met: still 16 HTTP attempts per task, and about 5 times slower than main.
- **Where:**
  - `lib/agentic/llm_client.rb:104` now always raises into `RetryHandler` (4 attempts).
  - `PlanOrchestrator` still retries the task 3 more times (`plan_orchestrator.rb:51-56`). `LlmRateLimitError` and `LlmServerError` say `retryable? true`, which overrides the type list.
- **Measurement** (`outage_spec.rb`, sleeps recorded rather than slept):

  | Provider state | Branch | HTTP attempts | Backoff | Worst-case wait per task |
  |---|---|---|---|---|
  | Persistent 429, 503 or 500 | this PR | 16 | 15 sleeps, 30.5 to 33.5 s | about 32 s, plus 16 request timeouts if the provider hangs |
  | Persistent 429, 503 or 500 | origin/main | 16 | about 2.9 s orchestrator + about 3.1 s RubyLLM (measured wall) | about 6 s |

  Planner calls go through the same path.
- **What's sound here:**
  - 400 and 401 are sent once and not retried, on both branches.
  - RubyLLM's own retries are off: 4 × 4 = 16, not 64.
- **Suggest:** set the orchestrator's default `max_retries` to 0 for LLM errors that `RetryHandler` already retried, or mark exhausted errors as non-retryable. Then there is one layer, at most 4 attempts and about 7 s of backoff.

## Minor

- **m1. A promote verdict resting on zero trials is valid and promotes** (`composition_ledger.rb:224-232`). `Verdict.new(outcome: "promote", trials: [])` gives `valid=true`, and `promoted_id` is set. The runner can't produce one today (no paired tasks gives a valid *inconclusive*, `statistics.rb:105`), but `record_verdict` is a public API. Invalidate a verdict with an empty `trials`.
- **m2. Validity `uses` is recorded but never enforced.** Only `expires_at` is read (`verdict.rb:105-108`). A verdict with `uses: 100` promotes for its whole 90 days.
- **m3. Ledger cost is linear per lookup, but paid twice per task and unbounded** (`composition_ledger.rb:244`, `:325-346`). Each `lookup` parses the whole file. Each task assembly calls it twice (`evidence?` and `choose`). Each fold rewrites the whole file with `pretty_generate` and fsync, even a no-op refold. There is no compaction. At 16 trials per outage task (B1), growth is fast. Measured (`bench/ledger_bench.rb`, 20 signatures and 5 compositions):

  | Trials | File | `lookup` | Allocated objects | RSS after lookup | Fold of 1 trial (rewrites everything) | No-op refold |
  |---|---|---|---|---|---|---|
  | 10k | 9.1 MB | 0.02 s | 180k | 75 MB | 0.025 s | 0.025 s |
  | 100k | 92 MB | 0.24 s | 1.8M | 431 MB (+134 MB for one lookup) | 0.31 s | 0.30 s |

  Nothing is O(n²). Writes are atomic: temp file, fsync, rename, under flock. Two gaps: no directory fsync, and a no-op fold still rewrites. Skip the write when nothing changed, and drop `journal` paths and `llm_attempts` from trial records, or index them.
- **m4. Journal replay became more quadratic** (`execution_journal.rb:396-397`, `state.attempts.count` per outcome line). Replay of one journal: 8k attempts take 1.08 s (main 0.18 s); 32k take 17.2 s (main 2.34 s). It only matters for long journals, but a hash of counts per task fixes it.
- **m5. Content hash depends on the Ruby bytecode version** (`agent_capability_registry.rb:55`). The same proc hashes `385be793…` on Ruby 3.3.6 and `21339…` on 3.4.13 and 4.0.x. It is stable across processes and patch releases. A Ruby minor upgrade re-keys every composition, which silently orphans evidence and promoted ids. That's defensible as a "host change" (ADR point 5) if it is surfaced; today it isn't.
- **m6. 401 both pauses the task for a human and records a failure against the composition** (see B1). Once the key is fixed and the run resumed, the composition stays at `0/1` and stays retired.

## Checked and sound

- **Cost journaled exactly once across retries** (429, 429, then 200): one `task_succeeded` with `cost 0.00006` and 3 `llm_attempts` (error, error, ok). Only the successful attempt carries cost. The replay cost is 0.00006 and the ledger trial cost is 0.00006. `RetryHandler`-level retries inside one task attempt create one trial, not three.
- **Non-retryable errors** (400 `LlmInvalidRequestError`, 401 `LlmAuthenticationError`): 1 HTTP attempt, no sleeps. Refusal and parse errors are not retried.
- **RubyLLM retries are off** in agentic's context (`agentic.rb:136`). Attempt counts confirm it.
- **Totals from records match main** on ordinary journals for tokens (300), cost (0.032) and declines (1). Runs and successes differ by design (unjudged), and failures differ because of B1.
- **Verdict edges:** a zero-width interval with identical arms gives a valid inconclusive (p 1.0), never a reject. A single task gives McNemar p = 1, so inconclusive. With no paired task the verdict is inconclusive. An invalid verdict keeps `test_outcome` and records inconclusive. A plan written after the first trial, or missing trials, invalidates a verdict. A budget stop invalidates it. Expired means `unknown` and doesn't promote (read).
- **Hashing cost:** about 0.02 to 0.11 ms per capability, paid once at `register`. All 8 standard capabilities register in about 28 ms in total, most of it not hashing. Assembly only looks hashes up. Hashes are stable across processes.
- **Late evaluation:** a later fold carrying an evaluation re-scores the trials, and a fold without one never un-judges them (read and covered by the specs).
