# PR #174 review: maintainability (Sam Rodriguez) and Ruby ecosystem (Riley Park)

Branch `phase1/record-keeping` @ 07dec32 against `origin/main` @ 28dd9ad. The `ai-software-architect` MCP server failed to connect, so the review applies the two members' perspectives from `.architecture/members.yml` by hand. Every repro ran offline, in scratch copies under `/private/tmp/claude-501/s/522662625965/scratchpad/maint-review/` and `.../mig/`. Scripts: `repro_order.rb`, `repro_after.rb`, `maint-review/bench.rb`, `maint-review/iseq.rb`, `mig/make_old.rb` and `mig/read_new.rb`.

## Blocker

### B1. Standard capabilities occupy the names users are told to register, and the conflict check makes that fatal
- **Where:**
  - `lib/agentic/agent_capability_registry.rb:76-81` (the conflict check)
  - `lib/agentic.rb:315-335` (`initialize_agent_assembly`, which registers the standard capabilities lazily)
  - `README.md:547-567`, `README.md:620-647`
  - `docs/agent_capabilities_api.md:20-43`
- **What breaks:**
  - **Both README capability examples raise.** They register `text_generation` 1.0.0, and the composition example also registers `data_analysis` 1.0.0; `Agentic::Capabilities::Examples` already registers both at those versions. Both examples ran without error on main.
    ```
    branch: agent_capability_registry.rb:79:in 'Agentic::AgentCapabilityRegistry#register': text_generation v1.0.0 is already registered with different content; register the change under a new version (Agentic::Errors::CapabilityConflictError)
    main:   exit 0 / :ok
    ```
  - **Order decides how bad it is.** Suppose a user registers their own `text_generation` 1.0.0 on `AgentCapabilityRegistry.instance` *before* anything initializes assembly. Then `initialize_agent_assembly` raises inside `register_standard_capabilities` and never sets `@agent_capability_registry`. Every later `Agentic.register_capability`, `assemble_agent` or `run` retries the initialization and raises again, so the assembly system cannot start at all (`repro_order.rb`):
    ```
    case A: Agentic::Errors::CapabilityConflictError: text_generation v1.0.0 is already registered ...
    true          # @agent_capability_registry still nil
    case A2: Agentic::Errors::CapabilityConflictError: ...   # permanently
    ```
  - **Overriding a standard capability is no longer possible at all.** If the user registers after initialization, overriding a standard capability at the same version fails too (case B). The CHANGELOG says a name and version are never reused, but it does not say that this rule now forbids overriding the gem's own example capabilities.
- **Fix direction (any one of these):**
  - Give the standard capabilities a namespace or a version users won't pick.
  - Let user registrations win over the standard ones: either the defaults register only when the slot is free, or a capability marked `standard` can be overridden.
  - At minimum, fix the README and docs, and make `initialize_agent_assembly` fail without leaving the system half-initialized.

## Major

### M1. A capability's content hash changes with the Ruby minor version, so composition ids change on a Ruby upgrade
- **Where:** `lib/agentic/agent_capability_registry.rb:34-61` (`implementation_code` and `instructions_of` hash the output of `RubyVM::InstructionSequence#disasm`).
- **What happens:**
  - Composition ids now include `sha256` (`composition.rb:91-100`).
  - Upgrading Ruby therefore re-keys every composition. Every trial and verdict in the ledger then points at ids that no candidate produces any more.
  - Machines on different Rubies that share one ledger split their evidence.
  - Non-CRuby falls back to `source_location.inspect`, so the absolute path ends up in the hash and moving the checkout re-keys everything too.
- **Repro** (same lambda, `maint-review/iseq.rb`):
  ```
  3.3.6  2dff4b75880c
  3.4.x  98c8549dba2e
  4.0.x  2a2373c9781a
  ```
  The gemspec allows `>= 3.3`. None of this is in the CHANGELOG or the README.
- **Fix direction:** hash something that is stable across Ruby versions (source text with whitespace normalized, or a declared `content_version`), or record `RUBY_VERSION` with the hash and document that a Ruby upgrade starts the evidence afresh.

### M2. Without a judge, only failures count, so one transient error retires a composition
- **Where:** `lib/agentic/composition_ledger.rb:369-386` and `lib/agentic/evidence_composition_strategy.rb:28` (`DEFAULT_RETIRE_BELOW = 0.34`).
- **What happens:**
  - In the default runtime (`Agentic.run`, no evaluation), a completed answer is *unjudged* and adds nothing, while any error (timeout, rate limit) counts as a failure.
  - So the score can only go down. With `candidate_models` or other versions available, nine good completions and one timeout move selection away from the default for good (`maint-review/agentic` repro):
    ```
    default: 0/1 unjudged=9 score=0.33
    next pick: model-b (f11e94450f6f lost 0/1; trying 18896925067d (untried))
    ```
  - Infrastructure errors (`LlmRateLimitError`, `LlmTimeoutError`, network errors) are counted against the composition.
  - ADR-027 may intend this asymmetry, but nothing in the CHANGELOG or the README says that unjudged deployments now pick on failures alone.
- **Fix direction:** count only failures the composition can be blamed for (an answer that is wrong or truncated, not a transport error), or leave scores alone until a run is judged.

### M3. A caller's `id:` becomes the line's identity, and replay silently drops lines that share one
- **Where:** `lib/agentic/execution_journal.rb:249` (`{id: SecureRandom.uuid}.merge(payload)`) and the `seen[entry[:id]]` check in replay.
- **What happens:**
  - `ExecutionJournal#record` is public. On main, `id` was an ordinary payload key.
  - On the branch, two lines that carry the same `id` (including two tasks) collapse into one when the journal is replayed:
    ```
    lines written=4 events replayed=2 completed=["t1"]
    ```
  - The CHANGELOG doesn't mention this.
- **Fix direction:** use a reserved key (`event_id` or `_id`) that the agentic runtime writes, and leave `id` alone; or refuse a payload `id` that isn't a String.

### M4. "Truncated" is worked out in three places, and the replayed state disagrees with the ledger
- **Where:**
  - `execution_journal.rb:490-494` (`outcome_fields`)
  - `composition_ledger.rb:370` (`outcome`, which derives truncation from `finish_reason` again)
  - `trials/subject.rb:37` (`truncated?`)
  - All three compare against the `"max_tokens"` literal.
- **What happens:**
  - Replay still puts a truncated `task_succeeded` into `completed_task_ids` and `outputs` (`execution_journal.rb:404-410`).
  - So `--resume` reuses half an answer as finished work, while the ledger counts the same line as a failure:
    ```
    replay completed_task_ids=["t"] outputs={"t" => "half an ans"}; ledger failures=1 truncated=1
    ```
- **Fix direction:** one predicate, for example `GenerationStats#truncated?`, or `ExecutionJournal.outcome_of(line)` that both replay and the ledger use. Replay should treat `completed: false` as not completed.

### M5. The spec_helper change hides B1, and the gem gives its users no public reset
- **Where:** `spec/spec_helper.rb:89-96` and `spec/regression/e8_stage_a_spec.rb:93-99`.
- **The hidden ordering bug:** without the blanket clear, the branch's own suite fails depending on the seed.
  - seed 1: 5 failures; seed 2: 16 failures; seed 3: 0 failures.
  - Every failure is a `CapabilityConflictError` from a spec that registers its own `text_generation` 1.0.0: `agentic_run_spec`, `cli_spec`, `cli_plan_command_spec`, `agentic_assembly_thread_safety_spec`, `concurrency_contract_spec`.
- **What downstream users will hit:** any downstream test suite that registers a stub `text_generation` will hit the same thing. The only remedy is the one the specs use: `Agentic.instance_variable_set` on three private ivars, plus `registry.clear`.
- **Fix direction:** add a public, documented `Agentic.reset_assembly!` (or a test helper), and use it in `spec_helper`.

### M6. The CHANGELOG misses several breaks
`CHANGELOG.md`, `[Unreleased]`. The CHANGELOG already lists `ReplayedState#attempts`, `fold`'s return value, the removed `FoldReport`/`FoldTrial`/`FoldCase`, `min_runs`, `Entry`'s new fields and `CapabilityConflictError`. It does not mention:
- `Trials::Runner::Result` has two new *required* members, `verdict` and `run_id`, so `Result.new(status:, dir:, ...)` without them raises an `ArgumentError`.
- `Standing` lost the members `promoted_id` and `promoted_at`; they are methods now. `Standing.new(promoted_id: ...)`, `#to_h` and pattern matching on them break.
- `Entry.new` with the 0.5 keywords now raises; the CHANGELOG says "gains", not "requires".
- The `id` key semantics in `ExecutionJournal#record` (M3).
- **The migration is one-way.** The first fold rewrites a format 1 file as format 2. Rolling back to 0.5 then reports the file as damaged ("not a ledger") and suggests `agentic ledger reset`, which would destroy both the new trials and the kept legacy data. Selection on 0.5 does degrade gracefully (`standing_for` rescues the error).
- `CapabilityConflictError` for the standard capability names (B1).
- Content hashes that depend on the Ruby version (M1).

## Minor
- `agent_capability_registry.rb:76-81`: the conflict check is a check-then-set with no Mutex, and the iseq disasm in between is long enough for the thread scheduler to switch. Two threads registering different content can both succeed, and the last one wins silently. The registry has never had a lock; this PR's new invariant isn't enforced under concurrency.
- `agent_capability_registry.rb:41,52`: `implementation_code` and `instructions_of` are public class methods and look like API. Make them `private_class_method`.
- `errors.rb:213`: `CapabilityConflictError` exposes neither `name` nor `version`, unlike its sibling `CapabilityNotFoundError#capability_name`. The hierarchy itself is right: `AgentError` covers "agent configuration and capability errors".
- `Verdict#to_h` and `AnalysisPlan#to_h` override `Data#to_h` with String keys, while `Composition#to_h` uses Symbol keys. `Verdict#invalidate` has to convert the keys back. The three value objects disagree about the same idiom.
- `verdict.rb:55-57`: `from_h(...).compact` drops a nil `id` or `decided_at`, and the constructor then makes up a fresh UUID or timestamp on every read. A hand-edited ledger therefore gets unstable verdict ids.
- `composition_ledger.rb:230-233`:
  - A plan with no `created_at` is reported as "its plan was written after its first trial", which is the wrong reason.
  - A malformed timestamp raises a bare `ArgumentError` from `Time.iso8601` inside the lock.
- `cli/ledger_commands.rb:24-28`: the CHANGELOG and the README say legacy evidence is "shown as legacy". `show` prints a single notice line; the legacy data itself is never shown.
- `execution_journal.rb:199,500`: `@agents` is cleared only on success or failure. Declined and paused tasks keep their `Agent` (and its client) alive for as long as the journal exists.
- `llm_client.rb:23-26`: `last_attempts` covers only the *last* `complete` call. A task that calls the LLM several times under-reports its attempts and their cost on the journal line.
- `execution_journal.rb:395-398`: attempt numbering counts the attempts seen so far for every outcome line, which is O(n²). Replaying 8,000 outcome lines takes 1.34 s on the branch against 0.35 s on main; replay was already superlinear on main.
- `ReplayedState` is a Struct, and `compositions` was renamed to `attempts` in the same position. Positional construction silently puts the old value into the new member.
- `ReplayedState#plans` is still filled in, but nothing in `lib/` reads it any more; it is redundant with `Attempt#plan_id`.
- `spec/support/ledger_helpers.rb`: the duck type of the deleted `FoldReport` now lives only in spec support. Document the `evaluation:` contract (`trials`, `test_case.metadata`, `passed?`) in `fold`'s YARD.
- The `forgotten` list in the ledger only grows (until `reset!`).
- Long methods:
  - `ExecutionJournal.replay` grew from 127 to 150 lines.
  - `CompositionLedger#trial_record` is a single dense hash literal.
  - `Runner#verdict_record` packs eleven arguments into one call.
  - `runner.rb` grew from 404 to 493 lines.
  - Splitting outcome classification out (M4) would shorten all three methods.
- **Intermediate commits that aren't green on their own:** not a problem under squash-merge, which the recent history uses. It matters only to someone who bisects the PR branch itself.

## Checked and sound
- **Migration.** I wrote a format 1 `ledger.json` and a journal with main's code; main counted the work as 2/2 and dropped the failure before the retry's success. Read with the branch's code:
  - The legacy file loads; `legacy` is non-nil; it holds no signatures and isn't counted.
  - Folding the old journal gives three attempts, with the retry's failure kept: 0/1 with 2 unjudged, no promotion.
  - The legacy data is still there after the fold.
  - Refolding returns `[]`, so it is idempotent.
  - `agentic ledger show` prints the legacy notice and the computed totals.
  - `agentic ledger reset --yes` gives an empty format 2 file, and `show` then reports an empty ledger.
- **Old journal lines** get content ids (`line-<sha>`), and two attempts are told apart.
- **Suite and lint.** The suite is green: 1746 examples, 0 failures, in a copy that is a git checkout. In a `git archive` copy, only `gem_contents_spec` fails, because the gemspec uses `git ls-files`; that comes from my setup, not the PR. `rake standard` is clean on the PR's files.
- **A scratch-dir mix-up, not a PR problem.** Another agent left an untracked `spec/security_review_spec.rb` in the shared `scratchpad/agentic` copy, and it has a lint offense. It isn't part of the PR.
- **Ruby idioms:**
  - Zeitwerk eager-loads `Verdict`, `AnalysisPlan` and `ExecutionJournal::Attempt`.
  - The new files carry `frozen_string_literal`.
  - The value objects are `Data`, and their constants are frozen.
  - `Verdict::OUTCOMES` is defined outside the `Data.define` block, which is correct, because constants inside the block would land in `Agentic`.
- **No leftovers.** Nothing in `lib`, `exe`, `docs` or `examples` still references `compositions`, `folded?`, `folded_plans`, `min_runs` or `Fold*`.
- **Ledger writes** still take an flock and land by rename. Verdict invalidation works and keeps `test_outcome`.
- **`RetryHandler`** logs sanitized messages. Turning RubyLLM's retries off happens after the user's `ruby_llm` blocks, as documented.
- **YARD** covers the new public methods. The exception is the two registry helpers above, which should be private rather than documented.
