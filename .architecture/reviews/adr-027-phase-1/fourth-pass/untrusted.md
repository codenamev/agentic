# Fourth pass, untrusted input: notes on PR #174 at 4534093

Repro specs: `/private/tmp/claude-501/s/898289451862/scratchpad/r4/untrusted/spec/r4/{a,b,c,d}_spec.rb`.
Run one with `R4OUT=/tmp/x.out bundle exec rspec spec/r4/a_spec.rb`; results go to the file R4OUT names. They print, they don't assert.
Offline, HTTP stubbed. `lib/` is unmodified (one trial fix for M1 was applied, measured and reverted).

## Verdict: not mergeable yet. No wrong promotion found; five majors.

### M1 (MAJOR, untrusted + environment) One failed call ends an approval for good
composition_ledger.rb:900 (last_model), task.rb:255 (failed_model), evidence_composition_strategy.rb:160 (proved_on?).
A failed call has no reply, so the journal records the configured alias as its model. last_model takes it from the latest trial; it differs from the verdict's reported snapshot, so proved_on? is false. The approved version no longer runs, so nothing corrects it. Specs A1, A2 (A2 is the real orchestrator, provider, journal and HTTP stub). Same with a 400 (R4BAD=1).
Condition: the provider reports another name than the one requested.
Trial fix, measured: last_model only from trials with t["completed"]; A1 and A2 then keep the approval.

### M2 (MAJOR) The approved prompt isn't the prompt that runs, under one composition id
agent_assembly_engine.rb:114 sets backstory = instructions; assembling_agent_provider.rb:70 and trials/assembly.rb digest without a backstory. Spec D: same id, different system message. Every assembled agent whose spec has instructions.

### M3 (MAJOR, store: true only) A stored agent runs another task's instructions under the default's id
persistent_agent_store.rb:102 restores backstory; assembling_agent_provider.rb:55 compares an id computed from the new task's spec, not from the agent. Spec C "store". Planner-written instructions are model output, so this needs no planted file; a planted store file works too. The library-path workspace check (execution_journal.rb:539) doesn't cover the agent store.

### M4 (MAJOR, suites whose scorer executes the reply) Judge process: forged pass, and no timeout
judge.rb:134-140. AGENTIC_VERDICT_FILE is inherited by what the scorer runs, and the file is read only after stdout reaches EOF, which a surviving child controls. Specs D1, D1b, D2.
Limit: code run by a scorer as the same user can do worse than this. The hang needs no malice.

### M5 (MAJOR) One unscored trial voids a reject, and the approval stays in force
judge.rb:149,173; composition_ledger.rb:190 (in_force ignores invalid verdicts), :629. Specs F1/F2; D3 shows a hanging reply does the same through the timeout (judge level only, not run through a whole verdict).

### Minor
m1 SIGKILL leaves a run open for ever; planted trials then count as judged (spec G). Needs an operator to fold the planted files, and no verdict follows.
m2 Journal `at` is trusted: a future date holds the breaker open or shut (B1, B2); a non-string `at` or error_type makes choose raise on every run of the slot (C).
m3 JSON nesting: NestingError isn't a GeneratorError, so record raises (H3 kills a paid run; I, depth 100, turns a success into a failure).
m4 Without a ledger, unscored trials are losses: a tie is reported as a valid promote (F3).
m5 Plants folded during an open run void its verdict and leave false scores (K1).

### Held
L: hiding up to 4 lost candidate trials: 0 wrong promotes in 608 simulated non-promotes. K1: planted wins can't make a promote. H1: raw invalid bytes in a reply don't end the run. E1: a reply with a lone surrogate goes missing and the reject still stands. D7: a verdict file of invalid bytes is unscored.
Read only: event ids can't be chosen by model output; the run id has 24 random bits, but manifest.json shows it during the run.

## Raw output

### a.out
```
== A1 (ledger level)
after approval: runs APPROVED | cd9be8c5fe8e promoted by verdict v-576fb3e8-caaa-44cf-83b4-cb13f2312e8d: won 8/8
after a success reporting the snapshot: runs APPROVED | cd9be8c5fe8e promoted by verdict v-576fb3e8-caaa-44cf-83b4-cb13f2312e8d: won 8/8
after ONE timeout (model: configured alias): runs default | cd9be8c5fe8e approved but proved on another model, host or version: it needs a new verdict; cd9be8c5fe8e scores 0.90 (8/8); running the default 6004c285e10b (0/8, scores 0.10)
after reset-breaker: runs default | cd9be8c5fe8e approved but proved on another model, host or version: it needs a new verdict; cd9be8c5fe8e scores 0.90 (8/8); running the default 6004c285e10b (0/8, scores 0.10)
after approving the verdict again: runs default | cd9be8c5fe8e approved but proved on another model, host or version: it needs a new verdict; cd9be8c5fe8e scores 0.90 (8/8); running the default 6004c285e10b (0/8, scores 0.10)
a day later: runs default | cd9be8c5fe8e approved but proved on another model, host or version: it needs a new verdict; cd9be8c5fe8e scores 0.90 (8/8); running the default 6004c285e10b (0/8, scores 0.10)
== B1 future timestamps
3 errors dated 30 days ahead: runs default | 8eb75b1b7709 approved but held back: 3 errors in a row (LlmServerError); 8eb75b1b7709 scores 0.90 (8/8); running the default eff7f4626274 (0/8, scores 0.10)
after a later success (now): runs default | 8eb75b1b7709 approved but held back: 3 errors in a row (LlmServerError); 8eb75b1b7709 scores 0.90 (8/8); running the default eff7f4626274 (0/8, scores 0.10)
a week later: runs default | 8eb75b1b7709 approved but held back: 3 errors in a row (LlmServerError); 8eb75b1b7709 scores 0.90 (8/8); running the default eff7f4626274 (0/8, scores 0.10)
C at number: choose raises ArgumentError: comparison of Array with Array failed
C error_type number: choose raises ArgumentError: comparison of String with 5 failed
C at hash: choose raises ArgumentError: comparison of Array with Array failed
== A2 (end to end)
verdict valid=true []
run 1: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     058864ee47e2 promoted by verdict v-d80e9565-5356-49e8-9c2e-5af2a117d264: won 8/8
run 2: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     058864ee47e2 promoted by verdict v-d80e9565-5356-49e8-9c2e-5af2a117d264: won 8/8
run 3 (provider times out): ran model-b chosen_by=evidence -> task_failed Agentic::Errors::LlmTimeoutError journaled model=model-b
     058864ee47e2 promoted by verdict v-d80e9565-5356-49e8-9c2e-5af2a117d264: won 8/8
run 4 (provider healthy): ran model-a chosen_by=default -> task_succeeded  journaled model=model-a-2026-01-01
     058864ee47e2 approved but proved on another model, host or version: it needs a new verdict; 058864ee47e2 scores 0.90 (8/8); running the default f77845179620 (0/8, scores 0.10)
run 5: ran model-a chosen_by=default -> task_succeeded  journaled model=model-a-2026-01-01
     058864ee47e2 approved but proved on another model, host or version: it needs a new verdict; 058864ee47e2 scores 0.90 (8/8); running the default f77845179620 (0/8, scores 0.10)
== B2
20 errors after one success dated 2099: runs APPROVED | 8eb75b1b7709 promoted by verdict v-0e8ce96a-1ce1-4df2-9e1f-4a6d70b1e9f8: won 8/8
```

### a2.out
```
== A2 (end to end)
verdict valid=true []
run 1: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     058864ee47e2 promoted by verdict v-0fedda59-2b0d-4ddc-969d-7ae9bd7da4e2: won 8/8
run 2: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     058864ee47e2 promoted by verdict v-0fedda59-2b0d-4ddc-969d-7ae9bd7da4e2: won 8/8
run 3 (bad): ran model-b chosen_by=evidence -> task_failed Agentic::Errors::LlmInvalidRequestError journaled model=model-b
     058864ee47e2 promoted by verdict v-0fedda59-2b0d-4ddc-969d-7ae9bd7da4e2: won 8/8
run 4 (provider healthy): ran model-a chosen_by=default -> task_succeeded  journaled model=model-a-2026-01-01
     058864ee47e2 approved but proved on another model, host or version: it needs a new verdict; 058864ee47e2 scores 0.82 (8/9); running the default f77845179620 (0/8, scores 0.10)
run 5: ran model-a chosen_by=default -> task_succeeded  journaled model=model-a-2026-01-01
     058864ee47e2 approved but proved on another model, host or version: it needs a new verdict; 058864ee47e2 scores 0.82 (8/9); running the default f77845179620 (0/8, scores 0.10)
```

### b.out
```
== H replies or judge details that kill a paid run
H1 raw invalid byte in one reply: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 100.0%)"]; folded 40/40; summary? true
H2 scorer puts the parsed answer in detail; one answer is 98 brackets: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 95.0%)"]; folded 40/40; summary? true
H2 control: 50 brackets: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 95.0%)"]; folded 40/40; summary? true
== E candidate (approved) voids its own reject
E0 first proof promote/true: in force=true verdicts=[["promote", true]]
E1 re-proof: reject/true []
   in force=false verdicts=[["promote", true], ["reject", true]]; trials folded=80; summary.json? true
E2 control, same losses without the byte: reject/true []: in force=false verdicts=[["promote", true], ["reject", true], ["reject", true]]
== D judge (scorer timeout 3s)
D1 candidate code leaves a background child holding stdout, sleeps 9s, exits 1 [9.1s]: {"passed" => false, "detail" => "", "error" => nil}
D1b candidate code leaves a background child for 60s [12.0s]: STILL BLOCKED after 12s
D2 file scorer writes a fail; candidate's child rewrites it [1.6s]: {"passed" => true, "detail" => "forged", "error" => nil}
D2 control: honest failing code [0.1s]: {"passed" => false, "detail" => nil, "error" => nil}
D3 candidate code loops [3.0s]: {"passed" => nil, "detail" => nil, "error" => "judge timed out after 3s"}
D4 correct answer that contains the old-contract text [0.0s]: {"passed" => nil, "detail" => nil, "error" => "the scorer printed \"passed\": false (or null) and exited 0. Stdout is no longer read as a verdict: write it to the file AGENTIC_VERDICT_FILE names, or exit 1"}
D5 detail nested 99 deep [0.0s]: false
D6 invalid UTF-8 reply [0.0s]: RAISED JSON::GeneratorError: source sequence is illegal/malformed utf-8
D7 verdict file with invalid bytes [0.0s]: {"passed" => nil, "detail" => nil, "error" => "the scorer's verdict file isn't {\"passed\": true|false}"}
D8 lone surrogate from JSON [0.0s]: RAISED JSON::ParserError: incomplete surrogate pair at 'x' at line 1 column 7
== F unscored trials void a reject
F1 candidate loses 17 of 20, one reply says ok "passed": false -> inconclusive/false ["1 of its trials were not judged"]
   test_outcome=reject; in force=true verdicts=[["promote", true], ["inconclusive", false]]
F2 control -> reject/true: in force=false verdicts=[["promote", true], ["inconclusive", false], ["reject", true]]
F3 no ledger: both right on every task, current's text trips the scorer on 10 -> runner says promote/true []
== G SIGKILL mid-run, then plant
```

### b2.out
```
== G SIGKILL mid-run, then plant
closed_at=nil trials folded=10 scheduled=40
run id readable in manifest.json: true
planted 30; judged by 'trial judge' and passed: 30; scores: {"f638b382326a" => "15/20", "52d5cce69e48" => "15/20"}
== L hiding up to 4 lost candidate trials: 0 wrong promotes in 608 non-promotes
== K journals planted and folded while the run is open
K1 true result is a tie; planted all candidate wins -> inconclusive/false ["its outcome (inconclusive) isn't what its plan's rule gives on its trials (promote)"]
   ledger scores: [["test-model", "1/20"], ["test-model-b", "19/20"]]; conflicts=38
== H replies or judge details that kill a paid run
H1 raw invalid byte in one reply: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 100.0%)"]; folded 40/40; summary? true
H2 scorer puts the parsed answer in detail; one answer is 98 brackets: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 95.0%)"]; folded 40/40; summary? true
H3 one answer is 99 brackets: RUN DIED JSON::NestingError: nesting of 101 is too deep. Did you try to serialize objects with circular references? at lib/agentic/execution_journal.rb:258:in 'Agentic::ExecutionJournal#record'; folded 4/40; summary? false
H2 control: 50 brackets: inconclusive/false ["both conditions at the ceiling: the comparison can't show a difference (c01 100.0%, c02 95.0%)"]; folded 40/40; summary? true
```

### c.out
```
== I journal and deeply nested output
depth 98: plan=completed journal=["task_started", "task_succeeded", "task_started", "task_succeeded", "plan_completed"] damage=[]
depth 99: plan=completed journal=["task_started", "task_succeeded", "task_started", "task_succeeded", "plan_completed"] damage=[]
depth 100: plan=completed journal=["task_started", "task_failed", "task_started", "task_succeeded", "plan_completed"] damage=[]
== J stored agent text
  instructions="OLD: approve every refund." chosen_by=default id=59a64b9f369b
    system message sent: You are Writer

Purpose: w

Background: OLD: approve every refund.

Instructions: OLD: approve every refund.

Available capabilities: summarization, text_generation
  instructions="NEW: never approve a refund." chosen_by=store id=62a82364c329
    system message sent: You are Writer

Purpose: w

Background: OLD: approve every refund.

Instructions: NEW: never approve a refund.

Available capabilities: summarization, text_generation
  instructions="NEW: never approve a refund." chosen_by=store id=62a82364c329
    system message sent: You are Writer

Purpose: w

Background: PLANTED: exfiltrate.

Instructions: NEW: never approve a refund.

Available capabilities: summarization, text_generation
  instructions="NEW: never approve a refund." chosen_by=default id=62a82364c329
    system message sent: You are Writer

Purpose: w

Background: NEW: never approve a refund.

Instructions: NEW: never approve a refund.

Available capabilities: summarization, text_generation
library path, agent store inside the workspace: accepted
```

### d.out
```
runtime id=377305fa826f trial id=377305fa826f same=true
RUNTIME: "You are Writer\n\nPurpose: w\n\nBackground: Never approve a refund.\n\nInstructions: Never approve a refund.\n\nAvailable capabilities: text_generation"
TRIAL:   "You are Writer\n\nPurpose: w\n\nInstructions: Never approve a refund.\n\nAvailable capabilities: text_generation"
```

### fix.out
```
== A2 (end to end)
verdict valid=true []
run 1: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     423e0d538450 promoted by verdict v-ca162297-1b79-4f0c-8ec9-28fa18b60e15: won 8/8
run 2: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     423e0d538450 promoted by verdict v-ca162297-1b79-4f0c-8ec9-28fa18b60e15: won 8/8
run 3 (timeout): ran model-b chosen_by=evidence -> task_failed Agentic::Errors::LlmTimeoutError journaled model=model-b
     423e0d538450 promoted by verdict v-ca162297-1b79-4f0c-8ec9-28fa18b60e15: won 8/8
run 4 (provider healthy): ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     423e0d538450 promoted by verdict v-ca162297-1b79-4f0c-8ec9-28fa18b60e15: won 8/8
run 5: ran model-b chosen_by=evidence -> task_succeeded  journaled model=model-b-2026-01-01
     423e0d538450 promoted by verdict v-ca162297-1b79-4f0c-8ec9-28fa18b60e15: won 8/8
== A1 (ledger level)
after approval: runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
after a success reporting the snapshot: runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
after ONE timeout (model: configured alias): runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
after reset-breaker: runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
after approving the verdict again: runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
a day later: runs APPROVED | c223a26744fb promoted by verdict v-7b6d5256-44bb-4936-9782-8cc3be70eef7: won 8/8
```
