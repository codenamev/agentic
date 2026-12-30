# Review 3 of ADR-027 Phase 1 (PR #174 @ dc52785): evidence semantics and operator mistakes

**Reviewers:** Jamie Chen (AI Agent Domain Expert) and Jordan Lee (AI Performance Specialist)
**Target:** `phase1/record-keeping` @ dc52785, copied by `git archive` to `scratchpad/r3sem`. The copy has no `.git`, so `spec/gem_contents_spec.rb` fails there; the other 1,847 specs pass.
**Method:**
- Every HTTP call was stubbed with WebMock, with fake keys only. Specs ran with `< /dev/null`.
- **Repro specs:** `r3sem/spec/review3/{env_errors,runtime,semantics,timeout_bias,six}_spec.rb`.
- **Scripts:** `r3bench/{breaker_sim,breaker_bench,retry_after,html,ledger_bench,ledger_bench_v1,replay_bench,hash_bench,assembly_bench}.rb`, with results in `r3bench/out.txt`.
- **Migration:** `r3mig/` holds `drive.rb`, a real 0.5.0 ledger (`w05`, `w05_f2`, `w05_rb`), and a ledger written by pre-release d54003f (`wd`).

All paths are under `/private/tmp/claude-501/s/522662625965/scratchpad/`.

**Threat-model classes** (ADR-027, "Phase 1 threat model"):
- **U:** untrusted input (model or agent output, run artifacts).
- **O:** an honest operator mistake.
- **E:** an honest environment (outages, a full disk, clocks). We treat E like O: Phase 1 has to get honest runs right.
- **P2:** hostile in-process code. Not a blocker.

---

## Phase 1 blockers

### R3-B1. Scores still change the running composition with no approval and no listed judge. The recommend-only gate can be bypassed in normal use. (O/E)
**Where:**
- `evidence_composition_strategy.rb:136-143`: after promotion, `pick_by_score` runs.
- `:231-242`: the pick is by highest score, with retirement at `:236`.
- `composition_ledger.rb:703-719`: scores come from every judged trial, whoever the judge is. `counted` (`:496`) gates verdicts only.

**Scenario:** an operator runs `agentic trial --fold` to *evaluate* a candidate, or folds a run with an evaluation report. They list no judge and approve nothing. The next production run switches to the candidate.

**Measured** (`semantics_spec.rb`):
- **No judges, no approval** (`R3_NO_JUDGES`): `runtime_choice` gives `"f03634828af7 lost 0/20; picking 3a361d6ea2e2 (20/20, scores 0.95)"`. The candidate runs in production. The verdict is uncounted, yet the unlisted judge's 40 trial scores drive the switch.
- **After an approval is dropped** (`R3_APPROVAL_DROP`): `"… recommended by verdict …, not approved; … picking 239659147c79 (40/40, scores 0.98)"`. The approval is irrelevant: the candidate runs either way.
- **One environmental error** (R3-M1 below) retires the default and switches to an untried candidate model.

**Why it blocks:** ADR-027 says "a person approves any change to the default composition". The first round's notes (line 165) relied on recommend-only selection to close the runtime impact of X1–X6, and the score path reopens it.

**Fix (minimal):**
- Until E8 and E7 pass, selection returns the default, or the approved promotion. Breakers may hold either back.
- Scores are shown, and appear in `reason`, but don't pick.
- If exploration among candidates is wanted now, it should be an explicit operator setting (`c.explore = true`), off by default, and logged as such.

### R3-B2. An errored trial drops its whole task from the verdict, so a candidate that times out where it would lose gets its loss erased. (U)
**Where:**
- `trials/runner.rb:234`: errored trials are excluded from the verdict.
- `statistics.rb:104`: only tasks both versions ran are paired.
- `outcome.rb:49`: a timeout is `errored`.
- `matrix.rb:182`: the default `max_errors` is 0.05, per condition, with no balance check (`runner.rb:401`).

**Scenario:** the model's output decides how long it runs. A reasoning-heavy candidate times out on its hardest task, exactly where it would have failed. Model output is untrusted input, and here it turns a loss into a missing pair.

**Measured** (`timeout_bias_spec.rb`; 20 tasks; the current passes 14; the candidate wins 6 tasks and loses task 20):

| Candidate on task 20 | Paired tasks | p | Verdict |
|---|---|---|---|
| answers wrongly (a loss) | 20 | 0.125 | inconclusive, valid |
| times out (`Faraday::TimeoutError`) | 19 | 0.031 | **promote, valid** |

One timeout is 5% of the candidate's runs, which is not above the 0.05 default.

**Fix:** the verdict has to survive the worst case for its missing cells.
- Impute each errored candidate trial as a loss, and each errored current trial as a win for the candidate.
- Mark the verdict invalid if that changes the outcome.
- Or re-run errored cells as recorded make-up trials before deciding.
- Also invalidate when errors are unbalanced between the arms.
- A timeout on the trial path (`max_retries 0`) should count as the composition's failure when the attempt ran past a latency set in the plan.

### R3-B3. Nothing enforces floors for the rules of proof: `alpha: 1`, `min_gain: 0`, six tasks and `max_errors: 0.9` all give valid, approvable promotes. (O)
ADR-027's threat model names exactly this: "enforcing floors for a plan's `alpha` and sample size".

**Where:**
- `trials/matrix.rb:211-225`: `validate!` checks only shape.
- `composition_ledger.rb:534-559`: `derived_problems` recomputes the outcome under whatever rule the plan states.
- `runner.rb:210-222`: the plan doesn't record power or `--underpowered`.

**Measured** (`semantics_spec.rb`, `six_spec.rb`):

| Plan | Result |
|---|---|
| `alpha 1, min_gain 0`, both versions identical (mean difference 0, p = 1.0) | **promote, valid**; `approve` succeeds; runtime picks it (`R3_FLOOR_ALPHA1`) |
| 1 task (`verdict_trials` 2), `alpha 1` | **promote, valid** on 2 trials (`R3_FLOOR_ONE_TASK`) |
| 6 tasks, `alpha 0.05`, `--underpowered` (MDE 51 points against a declared 10) | **promote, valid**, approved; the plan doesn't record "underpowered" (`R3_SIX`) |
| candidate errors on 18 of 20 tasks, `max_errors 0.9` | valid verdict on 2 paired tasks (`R3_MAXERR09`) |
| `Matrix.new` with alpha 0 or 1, min_gain 0 or −0.5, `max_errors` 1.0 or 2, `max_truncation` 1, ceiling 0 with floor 1, validity 100,000 days | **all accepted** (`R3_MATRIX_ACCEPTS`) |

**Proposed floors**, from configuration (an outside item: rules of proof), checked in `record_verdict` so a hand-written plan can't get around them. Breaking one gives an invalid verdict, with the reason.

| Setting | Default | Proposed check |
|---|---|---|
| `c.proof.max_alpha` | 0.05 | `alpha` in (0, max_alpha] |
| `c.proof.min_gain_floor` | 0.05 | `min_gain >= floor` |
| `c.proof.min_tasks` | 30 | paired tasks ≥ min_tasks, **and** the plan's MDE (recorded in the plan: `power.main`, `underpowered`) ≤ min_gain. `--underpowered` runs can't produce a counted verdict |
| `c.proof.max_errors` | 0.05 | plan's `max_errors` ≤ this |
| `c.proof.max_truncation` | 0.0 | plan's `max_truncation` ≤ this |
| ceiling and floor | — | 0.5 < ceiling ≤ 1 and 0 ≤ floor < 0.5 |
| validity | 180 days | `validity.days` ≤ 180 |

---

## Major

### R3-M1. Environmental errors raised outside Faraday are charged to the composition, and one of them switches production to an untried model. (E)
**Where:**
- `task.rb:211-214`: the type is the raw class name.
- `outcome.rb:57-59`, `:118-120`: the allowlist is matched by the last segment only.
- `llm_client.rb:171-178`: an unknown exception becomes a generic `LlmError`, which is a failure.
- `ruby_llm_error_map.rb:83-90`: every 4xx is an invalid request.

**Measured at the transport** (`env_errors_spec.rb`): these are fine, all errored (a timeout or network error):
- `Errno::ECONNRESET`, `ECONNREFUSED`, `EPIPE`, `ETIMEDOUT`, `EHOSTUNREACH`, `ENETUNREACH`;
- `SocketError` and `Socket::ResolutionError` (DNS);
- `OpenSSL::SSL::SSLError`;
- `Timeout::Error`, `Net::Open/Read/WriteTimeout`;
- `EOFError`, `IOError`, `Zlib::BufError`;
- 5xx, 520–524 and 529.

These are **charged**, although each is the machine's or the network's problem:

| Cause | Recorded as |
|---|---|
| HTTP **408** Request Timeout | `LlmInvalidRequestError` → FAILED |
| HTTP **425** Too Early | FAILED |
| HTTP **499** client closed (nginx) | FAILED |
| HTTP 200 HTML (captive portal or proxy login) | `NoMethodError` in RubyLLM's parser → `LlmError` → FAILED (`r3bench/html.rb`) |
| Gemini 400 `FAILED_PRECONDITION` "User location is not supported" | FAILED |

**Measured on the runtime path** (`runtime_spec.rb`; one exception, on the default's first run only, then everything is healthy). Each of these was recorded **FAILED** under its raw class name:
- `Errno::ENOSPC` (a full disk while writing an artifact);
- `Timeout::Error` from user code;
- `Errno::ECONNRESET`, `SocketError` and `OpenSSL::SSL::SSLError` raised outside Faraday;
- `Async::TimeoutError`;
- `Errno::EMFILE`.

In every case the default became `0/1`, scoring 0.33, so it was retired. **Runs 2–6 all ran the candidate model**, which was never tried or approved. The default never comes back, because unjudged runs can't raise a score.

With 3 judged passes first, it takes 4 errors to displace the default (3 errors give 3/6 = 0.5, a tie it keeps).

This is unfair because selection is greedy: only the composition running during the fault is charged. "Hits every candidate alike" doesn't hold.

**Fix:** map by class ancestry, not by name, before the last-segment rule. Exact additions to `ERRORED`, or a pre-classification in `TaskFailure.from_exception`:
- **Network:** `SystemCallError` subclasses `Errno::ECONNRESET`, `ECONNREFUSED`, `ECONNABORTED`, `EPIPE`, `ETIMEDOUT`, `EHOSTUNREACH`, `ENETUNREACH`, `ENETDOWN`; and `SocketError` (which covers `Socket::ResolutionError`), `OpenSSL::SSL::SSLError`, `EOFError`, `IOError`.
- **Timeout:** `Timeout::Error` (which covers the `Net::*Timeout` classes), `Async::TimeoutError`.
- **Machine:** `Errno::ENOSPC`, `EDQUOT`, `EMFILE`, `ENFILE`, `ENOMEM`, `EROFS`. These are a new kind, `LlmEnvironmentError` or "machine", errored and with its own breaker type.
- **HTTP:** 408 and 425 are timeout. 499 is cancelled. A 200 that isn't JSON (`text/html`) is network.

Everything else stays fail-closed.

### R3-M2. The health breaker never closes on its own, so a promoted, approved composition is benched for good after a 3-task blip. (E)
**Where:**
- `composition_ledger.rb:723-729`: only a success or a manual reset closes it.
- `evidence_composition_strategy.rb:129-143`: a held composition is never selected, so it can never succeed.

**Measured:**
- **Stuck** (`R3_BREAKER_STUCK`): promoted and approved b gets 3 × `LlmServerError`, then the outage ends. 30 runs pick **a 30/30**, a composition with a 0/20 record ("every candidate lost; picking d21b… (0/20)"). Meanwhile `ledger approvals` says b's approval is **"(in force)"**.
- **Realistic outages trip it** (`breaker_sim.rb`, which uses the ledger's own `breaker`):

  | Pattern | P(trip) in 10 tasks | Median tasks to trip |
  |---|---|---|
  | hard down (all 5xx) | 100% | 3 |
  | 60% 5xx, 40% timeout | 85% | 5 |
  | 50% refused, 50% timeout | 80% | 5 |
  | 429 and 5xx, 50/50 | 83% | 5 |
  | brownout, 50% ok | 51% (80% in 20 tasks) | 6 |
  | three types, a third each | 52% | 6 |

  So it trips in realistic outages. Combined with no cooldown, one brownout permanently displaces a promotion.
- **Strict alternation** (`R3_BREAKER_ALT`): 20 errors alternating `LlmServerError` and `LlmTimeoutError` don't trip it. The promoted composition kept being picked, each attempt costing 4 HTTP attempts and about 7 s. Alternating 503 and 504 is *not* such a case: both map to `LlmServerError`.

**Fix:**
- A **cooldown**, half-open: after `breaker_cooldown` (say 15 min, from config), allow one probe attempt. A success closes the breaker; an error re-arms it.
- Count **consecutive errored attempts of any errored type** for tripping. Keep the per-type count for the reason.
- `ledger approvals` and `ledger show` should say "approved, held back by the breaker".

### R3-M3. The breaker orders evidence by fold time, so with journals from several machines the fold order, not the run order, decides it. (E)
**Where:** `composition_ledger.rb:706`: `sort_by [recorded_at, at, index]`, and `recorded_at` is the ledger's clock at fold.

**Measured** (`R3_BREAKER_ORDER`):
- A success at 11:00 (after recovery) folded first, then three 503s from 10:00 folded later: **the breaker is open** after recovery.
- The reverse: three 503s at 10:00, then a 09:00 success folded later: **the breaker is closed** during the outage.

**Fix:** order by the attempt's own `at`. The ledger clock is the right clock only for plan-before-trial. Use `recorded_at` only to break ties, and use per-host order when hosts differ.

### R3-M4. With no judges configured, every verdict is silently uncounted, and `ledger show` and `ledger approve` don't say why. (O)
**Where:**
- `cli/ledger_commands.rb:169-174`: `format_verdict` has no counted or uncounted marker.
- `:79-85` and `composition_ledger.rb:386-389`: the approve error.

**Measured** (`R3_NO_JUDGES`):
- The runner prints one line at the start: "Its verdicts count only once it is listed…".
- `ledger show` prints `verdict v-…: promote 3a36… over f036…, 40 trials`, which looks counted.
- `ledger approve` then says **"no valid, unexpired promote verdict recommends 3a36…"**, which is false as worded: the verdict is valid and unexpired, only its judge is unlisted.
- Combined with R3-B1, the candidate runs anyway.

**Fix:**
- `show` marks "(not counted: judge not listed; see c.judges)".
- `approve` names the reason.
- The runner repeats the warning after the verdict is recorded.
- With `judges` empty, `show` prints one line at the top: "no judges listed: no verdict counts".

### R3-M5. A loose, one-field judge allowlist entry is accepted. (O)
**Where:** `agentic.rb:120-127` (`judges=` checks only for a non-empty Hash) and `:130-133` (subset match).

**Measured** (`R3_LOOSE_JUDGE`):
- `{"version" => "j1"}` matches a judge with a different scorer file, different assertions and an LLM model: `other: true`.
- `{"process" => "separate"}` matches every trial-runner judge.

The README's own example has only two fields (`version`, `scorers`).

**Fix:** refuse an entry that lacks `version`, `assertions_sha256` and `scorers`, and `model` when the judge uses one. Better still, require the full identity minus `started_commit`. `agentic trial` prints the exact entry to paste.

### R3-M6. An approval is silently dropped when a newer verdict appears, even a re-proof that agrees. (O)
**Where:** `composition_ledger.rb:151-170` (`promotion` needs the approval on the *latest* verdict) and `runner.rb` (nothing is printed after the fold).

**Measured** (`R3_APPROVAL_DROP`):
- Re-running the same passing proof, for example to renew before expiry, gives a new promote.
- The promotion is gone: "recommended by verdict v-f703…, not approved".
- The runner's output never mentions approval. Only `ledger approvals` shows "(no longer in force)".

**Fix:**
- When `record_verdict` supersedes an approved verdict, the runner and log say so: "approval a-… by ops (verdict v-…) no longer in force: re-approve with `agentic ledger approve …`".
- Optionally, carry an approval forward when the new verdict promotes the same candidate under a plan with the same hash.

---

## Minor

- **m1. The last-segment allowlist misfiles real classes** (`outcome.rb:41,49-50`; measured with `Outcome.classify`):

  | Class | Classified as | Should be |
  |---|---|---|
  | `ActiveRecord::ConfigurationError`, `Kamal::ConfigurationError`, a user's `MyApp::Tools::PermissionDeniedError` | errored, **and pause the task for a person** | composition bugs |
  | `Stripe::AuthenticationError`, `OpenAI::AuthenticationError` | pause | arguably fine |
  | `Async::Timeout::CancelledError` (a programming error) | errored | failure |
  | `Pipeline::Stop`, `Rake::Interrupt` | errored | failure |

  - **`Stop` is dead:** in async 2.46, `Async::Stop = Async::Cancel`, so the class name is `Async::Cancel`, which classifies as FAILED. It's an `Exception`, though, and a cancelled attempt isn't folded (measured: 0 attempts), so no harm today.
  - The breaker bounds the damage to 3 runs, but each of those pauses for a person.
  - **Fix:** match full names for pauses: `Agentic::Errors::*`, `RubyLLM::ConfigurationError` and `RubyLLM::UnauthorizedError`.
- **m2. `LlmServerError` raised without a 5xx status.**
  - RubyLLM's Cohere protocol raises `ServerError` on a 200 with finish reason `ERROR` (`protocols/cohere/chat.rb:145-147`). That can be deterministic for a prompt, and is never charged.
  - A 400 matching "currently overloaded" becomes `OverloadedError`, which is errored.
  - No agentic code builds `LlmServerError` except `ruby_llm_error_map.rb:118-119`.
  - Fix: map RubyLLM's server classes by status; a 2xx `ServerError` is a failure.
- **m3. Retry-After holds, with edges** (`retry_handler.rb:131`; `retry_after.rb`):
  - 20 s is honoured, as 3 × 20 s.
  - 3,600 s is capped to 3 × 60 s: **180 s spent per task** before an errored result that a 60 s cap can't fix. Give up at once when Retry-After is above the cap.
  - A 503's Retry-After is ignored (it isn't parsed).
  - `"1.5"` and `retry-after-ms` give nil, falling back to backoff; `"-5"` falls back to backoff.
- **m4. `max_errors` 0.05 per condition.** P(valid) with 100 runs per condition: 99.9% at 1% errors, 98.5% at 2%, 62% at 5%. The level is fine, but see R3-B2: the share isn't the problem, the dropped pairs are.
- **m5. Plan timing** (`composition_ledger.rb:571-574`).
  - **Held:** a 1-task, 2-trial run with stubbed HTTP has a 35–39 ms gap between the plan's `recorded_at` and the first trial's (5 runs). Trials are folded after the whole run, so an honest runner run can't hit the same millisecond. Only the spec helpers need `sleep 0.002`.
  - **But:** a clock stepped back 2 s during a run (NTP) voids the paid verdict: "its plan was written after its first trial" (`R3_CLOCK_STEP`). Fix: a monotonic ledger sequence number for plans and trials.
- **m6. N5, N6 and N7 from the second pass are unchanged.**
  - `ledger show` still hides conflicts.
  - `back_up_legacy` still re-parses the whole file on every write. Fold at 100k trials: 0.655 s, against 0.325 s with a `.v1` present.
  - Replay is still quadratic.

---

## Migration (rerun against dc52785)

**Real 0.5.0 to the branch** (`r3mig/w05`): holds.
- The first branch write creates `ledger.json.v1`, **byte-identical** to the 0.5 file (`cmp`).
- `show` reports the legacy evidence and points at `reset`.
- 0.5 journals fold, as unjudged trials under a content-blind id (`a63d7d899087`, empty hashes), as before.

**0.5.0 on a format-2 file** (`w05_f2`): holds.
- The run completes and leaves the file unchanged (`cmp`).
- 0.5's `ledger show` raises `LedgerDamagedError`.

**Rollback:** holds. `mv ledger.json.v1 ledger.json`, and 0.5 shows `015d… won 2/2 … promoted`.

**Pre-release d54003f ledger** (`r3mig/wd`; 404 forever and 429 forever):
- d54003f recorded `errored 2`.
- The branch refold changes 0 trials and adds **2 conflicts** (`composition_id`, `claimed_composition_id`): identity now comes from file bytes, so every pre-release id changed.
- The stale "404 = errored" trial is orphaned under the old id `7c83919b07fc`.
- `show` lists `7c83… won 0/0 (2 errored)` and doesn't mention the conflicts (N5).
- It's unreleased, but the PR notes should say branch-era ledgers need `ledger reset`.

The branch still reports `VERSION` 0.5.0, the same as the gem. Verdicts proved on the branch carry `"agentic" => "0.5.0"`, and become unproved at release (re-prove on version change). That's expected, but worth a CHANGELOG line.

---

## Performance (against the second pass)

| | dc52785 | second pass (d54003f) |
|---|---|---|
| fold, 1 new trial, 10k | 0.050 s | 0.051 s |
| fold, 1 new trial, 100k | 0.655 s (0.325 s with a `.v1`) | 0.58 s (0.32 s) |
| lookup, 10k / 100k | 0.020 / 0.242 s | — |
| per assembly, 10k | 15.2 ms | 11.8 ms |
| per assembly, 100k | 167.6 ms | 161 ms |
| per assembly, no ledger | 0.76 ms | 0.70 ms |
| replay, 32k attempts | 17.7 s | 17.3 s |
| register 8 standard capabilities | **30.7 ms** | 56 ms (with Prism) |
| content hash per capability | 0.010–0.066 ms | 0.06–0.20 ms |

**Breaker and approvals per task** (`breaker_bench.rb`; every trial in the looked-up signature):

| | 10k trials | 100k trials |
|---|---|---|
| lookup | 0.022 s | 0.396 s |
| lookup without the breaker | 0.021 s | 0.374 s |
| with 1,000 approvals | 0.024 s | 0.30 s |
| JSON parse alone | 0.009 s | 0.076 s |

- The breaker adds about 5%: a per-composition sort on every lookup.
- The approval lookup is noise.
- There are still 2 full parses per task (`evidence?` and `choose`).

Identity hashing without Prism is now cheaper than pre-fix.

---

## What held

- **Transport errors:** every Faraday-wrapped network, DNS, TLS and timeout error, and 5xx, 52x and 529, are errored and move no score (`env_errors_spec.rb`).
- **N1:** 404, 409, 413 and 422 are failures, each in 1 HTTP attempt.
- **N3:** Retry-After is honoured and capped at 60 s.
- **N4:** with `max_errors` defaulting to 0.05, one transient error no longer voids a verdict.
- **The breaker** trips at 3 in a hard outage and in most mixed outages. An all-held slot falls back to the default (`evidence_composition_strategy.rb:131-134`), as designed.
- **Cancelled attempts** (`Async::Cancel`) aren't folded.
- **Plan before trial** can't be hit by an honest runner run on one machine: the gap is at least the run's duration.
- **Migration:** 0.5.0 to the branch, the branch to 0.5.0, and rollback all behave as the CHANGELOG says.
- **Prism removal:** identity hashing is 2–10× cheaper.
