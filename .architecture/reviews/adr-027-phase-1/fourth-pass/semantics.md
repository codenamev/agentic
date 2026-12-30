# Fourth pass: evidence semantics (PR #174 at 4534093)

All reproductions are offline (WebMock). They live in the working copy `/private/tmp/claude-501/s/898289451862/scratchpad/r4/semantics`:
- `spec/r4/runtime_spec.rb`: real runner -> approve -> real orchestrator and assembly
- `spec/r4/trials_spec.rb`: real runner and ledger, default proof limits
- `spec/r4/approvals_spec.rb`: ledger only; `min_tasks` lowered by `allow_judge!`
- `r4/brute.rb`, `r4/reject.rb`, `r4/rerun.rb`, `r4/perf.rb`: plain Ruby
Run a spec with `rtk proxy bundle exec rspec --format progress --no-color FILE -e NAME < /dev/null`. They print results; they don't assert.

Verdict: NOT mergeable: F1 (a wrong, valid promote) and F2 (one outage ends an approval).

## BLOCKER

### F1. A generation the provider aborted on a 200 is a loss, and gives a valid promote
lib/agentic/trials/subject.rb:41-45. With no exception, any non-blank text, or any non-nil finish_reason, is "answered". RubyLLM passes unknown finish reasons through as lowercase symbols. trials_spec "1 finish reasons", "6 gemini". Both versions are equally good; the current version's reply is aborted on 8 of 40 tasks; default limits:

| reply on a 200 | verdict |
|---|---|
| finish_reason "error", partial or blank | valid promote, errored 0 |
| "insufficient_system_resource", partial | valid promote |
| "abort", partial | valid promote |
| Responses status cancelled / incomplete without details / in_progress, partial text | valid promote |
| Gemini promptFeedback.blockReason OTHER or SAFETY (request blocked) | valid promote |
| Gemini finishReason OTHER, blank | valid promote |
| no finish reason, partial text | valid promote (ambiguous: some servers never send one) |
| no finish reason, blank | invalid (correct) |
| "stop", blank | valid promote (as decided) |

Reply shapes were stubbed from my knowledge of those APIs, not captured from live providers.
Fix tried: answered only if finish_reason is nil, stop, max_tokens, tool_calls or content_filter. The error/abort/resource rows become invalid; 170 examples in 4 related spec files pass. The Responses rows still need the body's status, and a Gemini prompt block needs promptFeedback; not tried.

### F2. One failed runtime call ends an approval for good, with a false reason
lib/agentic/task.rb:255-257 records the REQUESTED alias as the model of a failed task with no stats. lib/agentic/composition_ledger.rb:900 takes it as last_model. lib/agentic/evidence_composition_strategy.rb:160 compares it with the dated name the verdict reported. runtime_spec "end to end":

    run 2 gpt-4.1-mini by=evidence            -> succeeded model=gpt-4.1-mini-2025-04-14
    run 3 gpt-4.1-mini by=evidence            -> failed LlmServerError model=gpt-4.1-mini
    (clock +2h, provider healthy)
    run 4,5,6 gpt-4o-mini by=default  "approved but proved on another model, host or version: it needs a new verdict"
    ledger approvals: "(in force)"; breaker=nil

One error, not 3; no cooldown. It can't heal by itself, because only a new trial of the approved composition can report the dated name again, and it no longer runs. Affects providers that report a dated name for an alias.
Fix tried: last_model from completed or truncated trials only. Runs 4-6 stay on the approved composition; the same 170 examples pass.

## MAJOR

### F3. The approved composition isn't sent what was proved, under the same id
a. lib/agentic/agent_assembly_engine.rb:114 sets backstory = instructions; assembling_agent_provider.rb configure sets instructions too, and the digest (assembling_agent_provider.rb strategy_for) omits backstory. runtime_spec "end to end", same composition id:
   trial:   "You are Summarizer / Purpose: ... / Instructions: Three bullets, no more / Available capabilities..."
   runtime: "... / Background: Three bullets, no more / Instructions: Three bullets, no more / ..."
b. The runtime user prompt is Task#build_prompt's template ("valid JSON only", the instructions a third time); the trial sends the bare task input.
c. Runtime tools (c.tools) aren't in the identity or in the trial. runtime_spec "runtime tools": trial tools nil, runtime tools [delete_file], same id, chosen_by evidence.
Both versions get the same distortion at runtime, so it isn't always wrong, but README says trials and runtime share "the instructions as the agent is told them". The backstory line predates this diff.
Fix: don't set backstory in build_agent; put a digest of the configured tools in Composition.settings_of (and offer or refuse them in trials); say in README that the task template isn't covered.

### F4. "In force" and "promoted" for approvals that never run
lib/agentic/cli/ledger_commands.rb approval_state, format_entry, approve. Only the breaker is checked.
- candidate with a content block: approve accepts it, approvals says "in force", show says "promoted ... (approved by Ada)"; runtime runs the default, block never sent. README says such parts exist in no runtime agent; the commands don't.
- trial with no capabilities: slot "summarizer:"; every runtime slot includes text_generation, so runtime says "no evidence for summarizer:summarize+text_generation".
- capability with a dependency: runtime slot report+summarize+text_generation, trial of the SAME composition id lands in chart+report+summarize+text_generation (runner.rb:320-323 uses all capabilities, runtime uses requirement names). Runtime note mentions no approval at all.
- F2 as well.
Fix: refuse or warn in approve when the candidate has non-capability parts; print "approved; runs only if a task's slot and identity match" instead of "in force"; let a matrix state its slot, or print the slot before the run.

### F5. Clock stepping back: a valid reject doesn't end the approval
composition_ledger.rb:576 sorts verdicts by decided_at, :578 approvals by approved_at. approvals_spec "a clock back", "a2":
    promote, approve X; clock -1h; valid reject of X -> in force=X, recommendation=X, no warning
    approve X; clock -1h; approve Y -> X runs
Same after a fast clock is corrected. The review's left-open item covers a step DURING a run, which fails safe; this one fails unsafe.
Fix: use insertion order (JSON objects keep it), or a stored sequence number.

### F6. Copies of a prompt count as tasks
suite.rb validate! checks ids only; min_tasks counts ids. trials_spec "3 repeated prompts": 3 distinct prompts under 30 ids, one of which differs between versions -> valid promote at default limits (10 discordant pairs that are one observation). The refusal "below the limit of 30" invites this.
Fix: count distinct (input, checks) for the plan's tasks, and refuse or warn on repeats.

### F7. Trial traffic holds back production
composition_ledger.rb breaker(): trial and runtime attempts of a composition share one streak. runtime_spec "trial 429": approved composition healthy in production; a re-proof trial hits 429 on its last 8 requests (trials don't retry, runtime does) -> next production run uses the default, "4 errors in a row (LlmRateLimitError)". Lasts up to breaker_cooldown.
By the same code a trial's success closes a breaker production opened (read, not run).
Fix: leave chosen_by "trial" attempts out of the breaker.

### F8. Two Gemini models can't be compared
runner.rb:148-156, subject.rb RequestRecorder. The hash covers provider, host and payload; Gemini puts the model in the URL. gemini-2.5-flash vs gemini-2.5-pro -> TrialRefusedError "send identical requests ... the difference between them never reaches the model". False, and no option gets past it. (First version of trials_spec "6 gemini"; the current one varies instructions instead.) Other providers with the model in the URL are likely affected (not run). Fails safe.
Fix: hash the requested model too.

## MINOR
- F9 validity.days above the limit is only found after the money is spent: days 365 -> no "won't count" line before the run, then invalid "holds for longer than 180 days". runner.rb say_what_counts doesn't call validity_problems.
- F10 percent mistakes: effect_of_interest 10, or difference_sd 0 or -0.0001, passes range_errors and turns the underpowered floor off (30 tasks, valid promote, no warning). alpha and min_gain still hold. effect_of_interest "0.5" raises NoMethodError. matrix.rb range_errors.
- F11 judge failures: 8 of 40 current runs unscored (scorer exit 3). With --fold: invalid. Without: summary.json valid=true, promote, unscored counted as losses (statistics.rb initialize). Printed as "approves nothing". In both, pass_rate shows 80% for 32 of 32 judged passes. One unscored trial also voids a paid verdict, while 5% errors are allowed (read).
- F12 reject's worst case isn't the worst: brute force with repetitions found 479 of 16,025 standing rejects that another completion turns inconclusive. Mostly a zero-width interval; at 30-80 tasks 147 of 400,000 sampled designs were non-monotone (n=32, 3 reps, min_gain 0.06: checked upper 0.0587, other completion 0.0643). Fix: try both directions for a reject.
- F13 superseded approval returns: approve X, then Y; Y rejected -> X runs again, though approvals called it "superseded". Fix: only the latest approval counts, or say it in the warning.
- F14 a reject by judge J2 ends an approval; delisting J2 brings it back (README/Standing say "for good").
- F15 a machine 1h fast errs 3 times: breaker stays open through 5 later successes, still open at 73 min, closed at 77. Fix: cap `at` at recorded_at.
- F16 reported model changes mid-run (first 40 requests 2025-01, rest 2025-06): valid promote naming 2025-01; last_model is 2025-06, so it wouldn't be proved_on. No warning.
- F17 reruns: two equal versions, 40 tasks, pass rate 0.5: P(at least one promote) 1.3% for 1 run, 7.1% for 5, 13.7% for 10, 26% for 20 (2,000 simulations). approve doesn't mention earlier verdicts on the same candidate.
- F18 README ~917 still says selection falls back to "the default and the evidence", and that approval needs the candidate's latest promote.

## Held
- Promote's worst case: 9,850 standing promotes with 4-9 tasks and 127 with 30-45, 1-3 repetitions, 1-4 missing trials: no completion of the missing trials changed any. 1-repetition rejects: 2,663 + 130, none.
- Runner and ledger: 24 random end-to-end designs (1-3 reps, half held-out, 0-5% 503s), with and without a ledger: same validity and outcome each time.
- min_tasks: adds missing trials to tasks, which can overcount, but the plan's own count and the error limit bound it for runner plans (read).
- days 180, max_errors 0.05, ceiling 1: accepted. alpha "0.05", days infinity: refused before any request.
- Blank reply with no finish reason is missing. Approving a composition after a reject needs a new promote.

## Cost (r4/perf.rb; folds only, journals pre-written, other reviewers on the machine)
| ledger | 640 folds | per fold | close | verdict | lookup | file |
|---|---|---|---|---|---|---|
| empty | 1.3 s | 0.9 -> 3.3 ms | 3 ms | 20 ms | 2 ms | 0.6 MB |
| 10,000 trials | 30.0 s | 47 ms | 46 ms | 93 ms | 44 ms | 8.0 MB |
About 5.1 GB rewritten in the second case (640 x file size). Acceptable next to 640 model calls. The 44 ms lookup is the cost of a selection.
