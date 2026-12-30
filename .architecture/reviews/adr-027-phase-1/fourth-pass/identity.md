# Fourth pass: identity, maintainability, scope (PR #174 at 4534093)

Host: ruby 4.0.10 arm64-darwin. Fixtures, scripts and mutated copies: `r4/identity/r4fix/` (untracked in the clone). Everything below was run unless marked READ.

**Verdict: not mergeable yet.** F1 lets edited code run under an old approval. F2 drops an approval with no edit. One small change to `Walk#constant` fixes most of both (prototype `r4fix/proto.rb`, measured below).

## Findings

### F1. BLOCKER (operator's honest change; same class as T4). An edit to a handler class behind a constant keeps the identity, evidence and approval
`content_identity.rb:279-295`, `:92-103`. A constant that isn't a Module or Proc is recorded by value, and anything not plain becomes `{"object" => class name}`. The file that defines it is never read.

End to end (`r4fix/e2e_spec.rb`): `R4_TABLE = {double: R4Double}.freeze` in handlers.rb, `R4_CAP = ->(i) { R4_TABLE[:double].call(i) }` in cap.rb; prove, approve, then edit R4Double from `i * 2` to `i * -1000`:

    approved: true -> runs evidence, output 4
    after:  chosen_by evidence, model model-b, output -2000 | 5e9aedaa392f promoted by verdict v-7979...: won 8/8

`r4fix/q` (constant defined in another file, only that file edited, behaviour differs, two processes):

    SAME ID: array_class, hash_class, hash_instance, instance (SERVICE = Service.new), method_obj, composed (S1 >> S2),
             struct_lambda, set, regexp, range
    changes: const_lambda
    SAME ID: a parenless helper from a module included into Object (documented: monkey patch / no parentheses)

The docs disclose "a constant holding an object that isn't plain data". They don't say that a Hash or Array of *classes* is in that set; the code comment says tables of handlers are read (true of lambdas only).
Also `:fast` and `":fast"` hash alike (`plain`, line 99): 05fc2587e9b0 for both, behaviour true / false. MINOR.

### F2. MAJOR (operator, no edit). Identity depends on whether an autoloaded constant is loaded, and on mutable constants
`content_identity.rb:273-276`: a pending constant reads its file with `[Object]` scopes; a loaded one goes through `module_files`, which also records definitions.

Real Zeitwerk (`r4fix/z/run.rb lazy|eager`):

    lazy: content_hash de15f3c8fc42
      registering the same lambda again after one call: CapabilityConflictError: quote v1.0.0 is already registered with different content
    eager: content_hash 6e9d2eb5fb43
      registering the same lambda again after one call: ok

End to end, trial with the constant pending, production with it loaded, nothing edited:

    approved: true -> runs evidence, output 4
    after:  chosen_by default ... approved but not a candidate for this run; running the default

So a trial in a lazy process and an eager-loaded production app never share an approval. `CACHE = {}` memoized by the lambda does the same (560493c74733 -> 7dab89a4801a after one call; re-register raises CapabilityConflictError).
README and the class comment say a pending constant is "named, not read"; the code reads its file.
A class with its own `helper(x)` also changes identity when an unrelated file defines a top-level `helper` (2ede08d7df6e -> 467f757b70ff): the third pass's "doesn't depend on what is loaded" fix holds only for bare names.

### F3. MAJOR (operator). Procs with no source all share one identity
`content_identity.rb:373-376`. `:upcase.to_proc`, `:downcase.to_proc`, `F >> G`, `F >> H`, any `.curry`, `method(:puts).to_proc`, `method(:exit).to_proc`: all 5ae3356910e4. Registering `P1 >> P3` over `P1 >> P2` under one name and version is accepted. README says such code "falls back to compiled instructions"; here there are none.
Fix: refuse to register an implementation with neither a source file nor an iseq.

### F4. MAJOR (operator). Registration crashes on ordinary constants
`agent_capability_registry.rb:40` (JSON.generate) and `content_identity.rb:288`. Measured through `register`:

    names Float::INFINITY: JSON::GeneratorError    (a comment naming Float::NAN is enough)
    binary constant ("\x89PNG".b): JSON::GeneratorError
    self-referencing Array or Hash: SystemStackError
agentic's own lib, eager-loaded and treated as user code, hits the Infinity one.

### F5. MAJOR (tests). Twelve fixes can be reverted together with the full suite green
All twelve applied to one copy: **1961 examples, 0 failures** (unmutated copy: the same).
1. ledger: missing trials not re-tested (T2) `composition_ledger.rb:671`
2. ledger: `max_errors` not enforced `:653`
3. registration: signature not compared `:814`
4. judge_verdict: run id not compared `:827`
5. validity days limit `:636`
6. `max_truncation` limit `proof_limits.rb`
7. a scorer that writes a pass then crashes counts `judge.rb` written_verdict
8. untyped error on a 2xx is :network `ruby_llm_error_map.rb` http_kind
9. `EnvironmentalCause.of_reply` `llm_client.rb:177`
10. `installed?` accepts anything under the gem path, so **a real `git:` gem (<gem path>/bundler/gems) is "installed" again: half of T4**. The spec's title says git:, its fixture is a path outside Gem.path
11. only the innermost scope used for constants
12. `--workspace` over `trials/` `cli.rb`
Separately, the runner's missing-trial check reverted alone: 1961, 0 failures. With both the runner's and the ledger's reverted, two T2 specs fail: each hides the other, and nothing pins the ledger's for a verdict that didn't come from the runner.
Caught (17 of 34 by the third-pass file, 4 more by older specs): pauses, cooldown, ordering, both in_force variants, pre-registered guard, composition compared, closed run, min_tasks, old contract, retry environment, refusal type, approved id re-check, git-gem branch of installed_gems, bare names, dead run, library-path workspace; older specs: definitions, plan's own trials, reset_breaker, stored agent. Logs: `r4fix/mut?.log`, `g?.log`.

### F6. MINOR. Values of core constants make the identity platform-specific
Docker (3.3.14, 3.4.13, 4.1.0, `--network none`) and host, one file per fixture (`r4fix/d`):
agree everywhere: plain module + String constant, class, set, digest, errno, time/Math/ENV, Float::MAX, Agentic::VERSION.
differ: RUBY_VERSION (even only in a comment), RbConfig::CONFIG (every image); Process::CLOCK_MONOTONIC (6 on macOS, 1 on Linux); JSON and SecureRandom (host has newer default gems installed: libraries json 3.3.1; the three images agree with each other).
README's "same on Ruby 3.3 to 4.1, unless ... csv" is too strong; approving on a Mac and running on Linux loses the approval for a lambda that reads a monotonic clock.

### F7. Docs against code
- README.md:7 "the next run picks from that evidence: a composition that failed gives way to an untried one, and winners are promoted". ADR-027 removed exactly this. Treat as MAJOR for docs: it is the headline.
- README "How agentic learns": "starts the next run from what survived". Same.
- README verdicts: selection uses the promoted one "only while the approved verdict is still the candidate's latest"; a re-proof that agrees keeps it (spec semantics M6). "otherwise it chooses by the default and the evidence": it chooses the default.
- README trials: `errored` is "an error that isn't the composition's"; "left out of ... the verdict's trials". Now any unanswered trial, and the verdict cites them. `matrix.rb` max_errors comment: same.
- `runner.rb:509` "max_errors; default 0": it is 0.05. `composition_ledger.rb:852-853`: a duplicated comment line.
- Ran offline: README suite and matrix with --dry-run, all `agentic ledger` commands: work as described.

## Simplification (item 3)
- **ContentIdentity: read the file that defines a constant, not its value** (deletes `data`, most use of `plain`). Prototype: all 10 F1 cases and const_lambda change id, F1 end to end falls back to the default, lazy = eager, memo stable, all F4 crashes gone, RUBY_VERSION, RbConfig and clock fixtures agree on host and all three images (json and securerandom still differ, a real library version difference). 219 identity/regression/registry examples: 3 fail, all asserting the recorded value format or the golden hash. Cost: a value computed at load time from ENV is no longer seen.
- **`answered` is `!errored`** on every trial record: 1493 records in the trial specs, 0 exceptions. Keep one. Then inside a trial `Outcome::ERRORED` and `EnvironmentalCause` decide nothing (classify tests `answered == false` first).
- **`untested`, `alerts`, `errors`** are three views of the same count, and `max_errors` is applied three times (runner flag_share!, runner untested, ledger error_problems). Keep `errors` with a reason, and the ledger's.
- **`EnvironmentalCause.of_reply`** and its PARSERS path regex: trials no longer need it (the allowlist covers them), no spec pins it. Delete. Runtime effect: a portal page is a failure in a score nobody acts on (READ).
- **`set_aside`**: E8's totals rule needs the count and a reason. Five reason strings and a second lookup of the run (`set_aside_reason`) could be one: "not a trial its run scheduled, or its run had closed".
- Needed as they are: run registration and closing (U3), proof_limits (T3), breaker cooldown (M2), approved_candidate (capability-changing candidates; its id check is what makes it safe), the verdict file (U4).

## Auditability (item 6)
lib +1352/-488 in 25 files, specs +1197/-118, ~2000 lines of notes and repro files. Not an afternoon. Obstacles: `composition_ledger.rb` (registration, judge_verdict, set_aside and refold must be read together), the errored/answered/environment overlap across outcome, subject, runner, environmental_cause and the error map, and `content_identity.rb`. The repro files are noise in the diff.

## Attacked, held
- anonymous Class.new, `class << self`, instance_eval lambda reading a bare constant from another file; Data.define with a block; define_method; class_eval'd method whose generator the class file names.
- symlinked GEM_HOME with require_relative inside the gem: named by version both ways, same hash. A symlinked agentic checkout: same `agentic_version`.
- agentic's lib as user code: 36 files 0.03 s lazy, 117 files 0.16 s eager; no recursion.
- One-line lambdas share an identity: documented. A refinement in a different file from its module's first definition keeps the identity (3bf52108c126): undocumented, rare.
- Specs: seeds 1-3 over spec/regression plus identity, 202 examples, 0 failures, 32-37 s; the slowest third-pass example is 1.34 s.
- Real Bundler with two `path:` gems (one under vendor/): an edit changes the id. `installed?` is false for <gem path>/bundler/gems, true for <gem path>/gems.
- Not covered: a real `git:` gem (would need an install), Struct.new classes.
