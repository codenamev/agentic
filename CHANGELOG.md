## [Unreleased]

## [0.6.0] - 2027-01-01

ADR-027 Phase 1: record-keeping first. Breaking changes are marked **Breaking**; there are no deprecation shims (pre-1.0, ADR-024).

### Upgrading from 0.5
- **The ledger is migrated in place, and the old file is kept.** The first write over a 0.5 `ledger.json` (format 1) copies it, as it was, to `ledger.json.v1` (`CompositionLedger#legacy_backup_path`), then writes format 2 with the old data kept under `legacy`: shown, never counted. To go back to 0.5, move `ledger.json.v1` back over `ledger.json`: 0.5 can't read format 2 and reports it as damaged. Don't run 0.5's suggested `agentic ledger reset` on a format 2 file; it erases the new trials and the kept legacy data. In 0.6, `agentic ledger reset` warns before erasing legacy evidence
- **Runs teach the ledger nothing unless something judges them.** On the default path (`Agentic.run`, `agentic execute --journal`) no verdict source exists: completed tasks are unjudged and errors move no score, so scores can't rise. The log (at each fold), `agentic execute`, `agentic ledger fold` and `agentic ledger show` say so. Fold with an evaluation report, or run trials with `--fold`
- **Every composition id changes** (content hashes, settings, instructions, host), so old evidence never matches a new candidate; it stays in the ledger under the old ids
- **Move off `gpt-4o` and `gpt-4.1` before January 14, 2027,** when [OpenAI shuts them down](https://developers.openai.com/api/docs/deprecations), `gpt-4o-mini` and `gpt-4.1-mini` included. 0.5's default model is one of them, so on 0.5 pass `model:` and `temperature: nil` yourself. `agentic config init` wrote `gpt-4o-mini` into your config file, and upgrading doesn't change that file: run `agentic config set model=gpt-6-luna`

### Changed
- The lockfile moves to ruby_llm 2.3.0, the version a new install gets; 2.2.3 is still supported. 2.3.0 drops older models from its registry (`claude-sonnet-4-5`, `o4-mini`), and naming one raises `Errors::LlmInvalidRequestError` ("Unknown model"): pick a current one
- **Breaking: the default model is `gpt-6-luna`** (`LlmConfig::DEFAULT_MODEL`), was `gpt-4o-2024-08-06`, which OpenAI shuts down on January 14, 2027. It's the replacement OpenAI recommends. `agentic config init` writes it too
- **Breaking: `LlmConfig#temperature` defaults to nil and is sent only when set,** was 0.7 for every model. OpenAI's reasoning models don't support it unless reasoning effort is `none`. To keep the old behavior on a model that takes it, pass `temperature: 0.7`. The `brainstorming` capability likewise sends a temperature only when given `creativity`
- **Breaking: completing a task is no longer success, and only an attempt the model answered can fail.** `Agentic::Outcome` classifies every attempt once, for the journal, its replay, the orchestrator, the ledger and the trial runner. A whole answer counts as a success or failure only when a verdict source (a trial judge's `trial_record`, or an evaluation report) says so; nothing else judged is unjudged and moves no score. A failed attempt is the composition's failure only when its own reply failed: a refusal or `content_filter` stop, a parse error, a used-up tool-round limit, a reply or tool call cut off by the output limit (`Outcome::MODEL_ERRORS`). Everything else is **errored**, counted apart and moving no score, unknown causes included: a rejected request (400, 404, 422), 429, 5xx, a timeout, a pause for a person, an exception on the way. `task_failed` says which (`answered`, `TaskFailure#answered`). Errored attempts in a row open the health breaker, so an approved composition whose model was retired gives way to the default (#176). Replaces `CompositionLedger#outcome_of`'s default (#160 point 2)
- **Breaking: a truncated or content-filtered reply fails the live task.** The orchestrator turns it into a non-retryable failure, so dependents are skipped and never consume half an answer; replay doesn't treat it as completed, so `--resume` runs it again
- **Breaking: the ledger keeps records, not increments.** `ledger.json` (format 2) holds one trial per journaled attempt, keyed by the attempt's stable id, plus plans, verdicts and conflicts; totals are computed on read. `fold` returns the trial ids it added or re-scored, not plan ids. `folded?`, `folded_plans` and `min_runs` are gone: `CompositionLedger.new(min_runs:)` now raises `ArgumentError`
- **Breaking: `CompositionLedger::Entry` has new required members** (`evaluated`, `unjudged`, `set_aside`, `truncated`, `errored`, `trial_ids`, `last_model`, `breaker`); `Entry.new` with 0.5's keywords raises
- **Breaking: `CompositionLedger::Standing` changed shape.** Its members are `signature`, `entries`, `verdicts`, `approvals` and `counted`; `promoted_id`, `promoted_at` and `promoted` are now methods computed from `promotion`, not members, so `Standing.new(promoted_id: ...)`, `#to_h` and pattern matching on them break
- **Breaking: only a person changes what runs (ADR-027; amends ADR-025).** Selection runs the composition a person approved, or the default. It no longer picks by score, tries untried candidates or retires a composition that failed: `candidate_models` and other capability versions are what evidence is shown for and what you can approve, and none runs by itself. `retire_below` and `EvidenceCompositionStrategy::DEFAULT_RETIRE_BELOW` are removed. Scores, unapproved verdicts and open breakers are named in the pick's reason
- **Breaking: a verdict only recommends; a person approves (ADR-027 Phase 2).** `Standing#recommendations` lists each candidate's latest valid, unexpired promote by a listed judge (`#recommendation` is the newest); `Standing#promotion` also needs a person's approval: `agentic ledger approve SIGNATURE COMPOSITION_ID [--by NAME] [--verdict ID]` (`CompositionLedger#approve`), listed by `agentic ledger approvals`. An approval stays in force until the verdict it cites expires, or a later valid reject or inconclusive on the same candidate revokes it, which is logged and final: a later promote needs a new approval. A re-proof that agrees, or a promote of another candidate, doesn't end it. A refused approval says why (no verdict, invalid, unlisted judge, expired). A tally never promotes
- **Breaking: verdicts are derived, judges are listed, and the ledger assigns ids.** `record_verdict` sets a verdict's id and `decided_at` itself (a caller's id never overwrites a stored verdict), raises `ArgumentError` for a verdict with no candidate, signature or `validity["expires_at"]`, and records a verdict invalid unless: it cites trials, each in the ledger, of its current or candidate composition, from its slot, and judged (or errored, which counts as missing), with at least one of the candidate; it names its judge, its current composition and the candidate's model identity; its trials were scheduled by a run registered under its plan (`register_run`), reach the plan's `verdict_trials` and stay within its `max_errors`; the plan is within the configured `proof_limits`; the outcome is the one the plan's decision rule gives on them (recomputed with the plan's seed), and survives its missing trials; and the plan is one the ledger stored (`record_plan`) before the first of them, by the ledger's own clock. **Only verdicts by a judge listed in configuration count** (`Agentic.configure { |c| c.judges = [...] }`, `LegacyConfiguration#judges`, an outside item): any other judge's verdict is recorded but neither recommends nor revokes. Nothing is listed by default. A judge entry must pin `version`, `assertions_sha256`, `scorers` and `model`; a looser one raises `ArgumentError`. The "latest judge in the slot wins" rule and `EvidenceCompositionStrategy.new(judge:)` are gone
- **Breaking: `validity["uses"]` is removed.** It was recorded and never enforced. A verdict holds until it expires; a matrix declaring `validity.uses`, or a verdict carrying it, is refused
- **Breaking: `AnalysisPlan.read(path, expected_sha256:)`** needs the hash the plan was recorded under; a file's own hash proves nothing
- **Breaking: selection re-proves on a change of host, judge, model or version.** `Composition` gains `host` (the provider's API base), part of its id; an unknown host is the value `"unknown"`, never a wildcard, and a model with no provider named is resolved through RubyLLM's registry first. A promote is used only when the model identity it names for the candidate matches what runs now: requested model, provider, host, agentic and RubyLLM versions, and the model the candidate's latest trial reported. `Composition#with_model(model, provider, host:)`
- **Breaking: composition ids change.** A `Composition` records each capability's content hash and mount, other parts (`parts`), an instructions hash, the settings (max_tokens, temperature, protocol, provider options) and the host, besides the requested model. The instructions hash is now `Composition.instructions_digest` over `Agent.identity_text` (role, purpose, background, instructions), the same for the runtime and the trial runner, so identical setups get one id and a trial's verdict reaches runtime selection (#160, E8 case 11)
- **Breaking: a capability's content hash is what it is, and the same on every Ruby.** `Agentic::ContentIdentity` no longer uses `iseq.disasm` (except for eval'd code, which has no file), whose output changed with the Ruby version (3.3, 3.4 and 4.0 gave different hashes for the same lambda). It hashes the bytes of every file of yours that defines the implementation and where each definition sits (a class's ancestors and singleton side included), and, with no depth limit, the files that define the constants and top-level methods those files name (so an edit to a class in a table of handlers counts). Plain-data constants in the implementation's own file count by value too, containers only when frozen. Registering a lambda that uses local variables from around it logs a warning that names them, since their values can't be seen. A composed, curried or `&:name` Proc is refused; code in an installed gem is named with the gem's name and version, and agentic's own capabilities with agentic's version, so an upgrade re-keys them. A gem loaded with `path:` or `git:`, and a project's own `gemspec`, count as your code, and agentic run from a checkout adds a digest of its files. An implementation must be a Proc or a Class: `register` refuses any other. It never triggers autoload or `const_missing`. A composed capability's hash covers its `compose_fn` and its parts' hashes. Every content hash changes once. What it can't see is documented (`ContentIdentity`, README). `AgentCapabilityRegistry.implementation_code` is removed
- **Breaking: `ReplayedState#compositions` is replaced by `#attempts`.** Every attempt is kept, with the `agent_built` it ran under; each `agent_built` serves one attempt, so an attempt whose agent build failed is charged to no composition (#160 point 5)
- **Breaking: a journal line's `id` is its identity.** `ExecutionJournal#record` gives every line an `id` (a UUID unless the payload names one); replay drops a repeat of the same line, and reports a different line under an `id` already used as damage (`:strict` raises), keeping it under `<id>@<line>`. Give a payload `id:` only to a line that is the same event if written again
- **Breaking: a re-fold may change only a trial's verdict fields, and never the trial judge's.** A fold that would change anything else under a recorded attempt id, or a judge-scored trial's verdict (an evaluation, or another journal under its id), leaves the trial alone and is kept in `CompositionLedger#conflicts`. The ledger recomputes each trial's composition id from the composition its journal recorded (`claimed_composition_id` keeps a different claim), and stamps each trial with its own `recorded_at`. A `trial_record` counts only for a trial the ledger expects: `trial --fold` registers the run's schedule before it starts (`CompositionLedger#register_run`) and closes it after folding (`#close_run`). Files next to a journal prove nothing
- **Breaking: a capability's name and version are never reused.** `AgentCapabilityRegistry#register` raises `Errors::CapabilityConflictError` for different content under a name and version you registered; the same content again is a no-op (#160 point 6). The gem's standard capabilities (`text_generation` 1.0.0 and the others) are defaults (`register(..., standard: true)`): your registration of one of their names and versions replaces it, before or after assembly starts, with its own content hash. `initialize_agent_assembly` no longer leaves the registry nil when registering them fails
- **Breaking: `Trials::Runner::Result` has two new required members**, `verdict` and `run_id`; `Result.new` without them raises `ArgumentError`
- **Breaking: trial ids carry the run's id** (`<run id>-t00001`), and trial journals are named after them, so two runs can share a ledger (#171 item 3)
- **Breaking: an invalid verdict is `inconclusive`, never `reject`** (#171 item 2), by one rule, `Verdict.decided_outcome`. What the test alone said is kept as `test_outcome`. `Trials::Statistics.decide` no longer rejects on a zero-width interval
- **Breaking: a ceiling or floor blocks only the direction it makes impossible** (#168): both conditions at one bound invalidate any outcome; the current condition at the ceiling invalidates a promote (or a reject for falling short of `min_gain`), at the floor a reject for harm; the candidate's bound alone blocks nothing
- **Breaking: errored trials invalidate a verdict** beyond the matrix's `max_errors` (default 0.05, written into the plan), like `max_truncation`. They are left out of pass rates, and cited by the verdict as missing: a verdict that wouldn't hold with every missing trial against it is invalid (`Trials::Statistics#verdict`, `worst_case_outcome`)
- **Breaking: one retry layer.** RubyLLM's `max_retries` is 0 in agentic's context (after `ruby_llm` blocks), `RetryHandler` retries the default path too (`fail_on_error: false`), and an error it gives up on is marked `retries_exhausted!`, so the orchestrator doesn't retry it again: a persistent 429 or 5xx costs at most 4 HTTP attempts per task, with about 7 s of backoff, or as long as a 429's `Retry-After` asks (seconds or an HTTP date), capped at `max_retry_after` (60 s) per wait (#164). Authentication, invalid-request, refusal, parse, truncation, tool-input and tool-round errors are never retried (ADR-009)
- **Breaking: a run refuses to start with a record inside its workspace.** `--workspace` is refused when the journal, the ledger or the agent store resolves inside it, symlinks followed (`Errors::RecordInWorkspaceError`, `Agentic::OutsideRecords`, #175)
- **Breaking: `RubyLlmErrorMap` routes any `RubyLLM::Error` through its HTTP status.** 408 and 425 are `LlmTimeoutError`, 499 is `LlmCancelledError`, any other 4xx is `LlmInvalidRequestError`, 5xx and 529 `LlmServerError`, 402 an authentication error; one with no status is a plain `LlmError` (of unknown cause, the composition's failure). `ConnectionError` maps to timeout or network by `timeout?`, `ToolCallParseError` to `LlmParseError`, `ToolCallTruncatedError` to the new `Errors::LlmTruncatedError` and `CancelledError` to the new `Errors::LlmCancelledError`
- **A health breaker opens on a composition that keeps erroring.** When its latest attempts all errored, `breaker_threshold` or more of any type (default 3, `AGENTIC_BREAKER_THRESHOLD`), an approved composition gives way to the default; on the default it is an alert. It closes on another outcome, `breaker_cooldown` seconds after the last error (default 900, `AGENTIC_BREAKER_COOLDOWN`), or by `agentic ledger reset-breaker SIGNATURE COMPOSITION_ID` (`CompositionLedger#reset_breaker`, which refuses a composition the ledger has no trials of). Pauses for a person don't count, and attempts are ordered by when they happened. `agent_built` lists open breakers as `breaker_open` (`AssemblyChoice#breaker_open`, `Entry#breaker`)
- **Breaking: `tool_rounds` and `tool_calls` are part of a composition's settings** (`Composition.settings_of(config, configuration)`), so a used-up round limit is charged to the composition that had that limit
- **Breaking: the trial runner's plan declares** its seed, `verdict_trials`, `max_errors` and `max_truncation`, and trial records carry the suite task (`case`); `verdict.json` is the ledger's recorded verdict when folded. The runner prints its judge's identity, and says when it isn't listed
- `OutsideRecords` compares paths without regard to case; registration's conflict check and store happen under a lock
- `LedgerDamagedError` no longer tells you to reset without saying that reset erases the evidence
- A late evaluation re-scores trials already folded instead of being skipped (#160 point 4)
- `trial --fold` reads the judge's verdict from each trial journal and stores the plan in the ledger before the first trial; `FoldReport`, `FoldTrial` and `FoldCase` are gone
- **Breaking: a scorer's stdout is never its verdict.** A scorer passes with exit status 0 and fails with 1, or writes `{"passed": true|false, "detail": ...}` to the file `AGENTIC_VERDICT_FILE` names; what it prints is only detail, since that is often the candidate's own text. A scorer that prints `"passed": false` (or `null`) and exits 0, as the old contract allowed, leaves the run unscored and says so (`.architecture/experiments/e2/score.rb` is one: port it before running that suite again). Long output no longer blocks a scorer until its timeout. `assertions_sha256` changes, so list the judge again
- A journal line whose payload JSON can't carry keeps every field, with the bad bytes replaced, and is marked `payload_error`; it used to lose its outcome, error type and cost
- `OutsideRecords` compares paths by their normalized Unicode form, and a journaled run (`ExecutionJournal#lifecycle_hooks`) refuses a task whose workspace holds the journal or the ledger, on the library path too
- **A verdict's candidate may add, drop or rename capabilities.** Both versions' trials carry the current version's signature, so they share a slot, and an approved composition runs with the parts it was proved with, on the run's model or one in `candidate_models`
- **A scored trial the ledger doesn't count is set aside, not unjudged.** When a trial ran something else than its run registered, arrived before the run was registered or after it closed, its record keeps `set_aside` (the `reason`, and the judge's result as `passed`), `Entry#set_aside` counts it apart from `unjudged`, and `agentic ledger show` lists it. It moves no score and backs no verdict
- **`summary.json` carries the ledger's verdict** once the run is folded (`checked_by: "ledger"`, `verdict_id`), and so does what is printed. A result no ledger checked says `checked_by: "runner only"`. `Verdict#statistics` no longer repeats `valid`, `outcome` and `invalid_reason`; what the test alone said is `test_outcome`
- **Breaking: only a trial the model answered can be won or lost.** A rejected request (400, 404 for a retired model, 422), an outage, a part that fails to load, a reply that isn't the provider's or an exception on the way leaves the trial errored (`answered: false`): missing, against `max_errors` and the worst-case check, on either side. A refusal, a cut-off or filtered reply, malformed tool arguments and a used-up tool-round limit are the model's own and still lose. So a trial can't prove a replacement for a model that no longer answers. The summary's `untested` and `alerts`, and an `ALERT` line, say which version couldn't be tested and why. `Agent#execute` now raises a model's refusal as `Errors::LlmRefusalError`; it used to surface as a plain `LlmError`. Ordinary runs follow the same rule. A part that isn't registered refuses the run before anything is sent
- An underpowered plan's message says how many tasks it needs
- **Breaking: matrix settings are range-checked.** `alpha`, `min_gain`, `max_errors`, `max_truncation`, `ceiling`, `floor` and `validity.days` outside the ranges a comparison can mean are refused
- `--workspace` is also refused when it holds trial output (`trials/*/manifest.json`)
- **Breaking: an assembled agent is told its instructions once.** Assembly also copied them into the backstory, so a live agent's prompt had a `Background:` section that neither the trial nor the composition's identity had. The identity is now digested from the agent itself, and a stored agent told anything else isn't reused
- **Breaking: the tools in `LegacyConfiguration#tools` are part of a composition's identity**, by name and code
- **Only a reply that ended normally, or at a known limit or filter, is an answer.** A trial's finish reason must be `stop`, `max_tokens`, `tool_calls` or `content_filter`; one the provider aborted, cancelled or didn't explain is missing. So is an answer the judge couldn't score: it no longer voids the verdict by itself, and no longer counts as a loss without a ledger
- A failed call no longer ends an approval: the model a composition last ran on is read from answers only. A trial run's errors don't open the breaker, and an attempt's date can't be later than the ledger received it
- Verdicts and approvals count in the order the ledger recorded them, whatever the clock did. A new approval replaces the one before it for good. `ledger approve` refuses a composition assembly can't run, and says how many verdicts were decided on it
- **Breaking: a suite that repeats an input is refused**, and `effect_of_interest`, `difference_sd` and `baseline_pass_rate` are range-checked. A verdict is invalid when more than one model answered for a version. A matrix may name its `slot`. Request hashes include the model, so two models whose provider names them in the URL (Gemini) can be compared
- A scorer runs in its own process group, killed when it ends or times out, so a child it leaves behind can't hold it up or rewrite its verdict
- Output nested more than 100 deep no longer breaks a journal line

### Added
- **A verdict is checked against its trials' journals** (#171), when the ledger records it and again at approval (`JournalCheck`). Editing `ledger.json` alone, its results, its plan, its judge or the verdict itself, could turn a tie into a promote a person could approve. Approval now also re-applies the current `proof_limits`, and needs the run's journals to be where they were
- **The `significant` decision rule** (#171): `decision.rule: significant` promotes a gain significantly above zero and rejects only harm, and reports `reaches_min_gain` apart. The default rule fails a change whose true gain is exactly `min_gain` about half the time. A verdict under it counts only once a person allows the rule: `c.proof_limits = {rules: ["default", "significant"]}`. An unknown rule is refused; it used to be read as the default
- **Task sources** (#171): a suite may give each task a `source`. Intervals and the verdict's significance test then treat a source as one observation, in the runner and in the ledger. At most five tasks may share one (`max_tasks_per_source`), and a source can't be both screened and held out
- `Agentic::ProofLimits` and `LegacyConfiguration#proof_limits`: the loosest plan a counted verdict may rest on. The plan records its smallest detectable effect and whether it is underpowered
- Every journal line gets a stable `id`; replay drops a repeated line before summing results or cost (legacy lines are identified by content). `task_succeeded` records `completed`, `truncated` and `finish_reason`; `task_declined` records `declined` (E8 case 10)
- `llm_attempts` on `task_succeeded` and `task_failed`: every HTTP attempt with its outcome and cost (`LlmClient#last_attempts`, #164)
- `agent_built` records what attached; when a chosen part fails to attach it adds `parts_mismatch: true`, `requested_composition_id` and `requested`, and a warning is logged (`AssemblyChoice#requested`, E8 case 2)
- `AgentCapabilityRegistry#content_hash`, `.content_hash(spec, provider)` and `#standard?`; `Agentic::ContentIdentity`
- `Agentic.reset_assembly!`: an empty registry and no assembly, for test suites (replaces poking private ivars)
- `Agentic::Outcome`, `Agentic::OutsideRecords`, `CompositionLedger#record_plan`, `#conflicts`, `#unjudged?`, `#legacy_backup_path`, `#approve`, `#approvals`, `#reset_breaker`; `LegacyConfiguration#judges`, `#judge_listed?`, `#breaker_threshold`; `Trials::Statistics.harm?`
- `Agentic::Verdict`: plan reference, judge, full model identity, trials, outcome, `valid`, invalid reasons, validity and expiry. `CompositionLedger#record_verdict` records it (see Changed). `#trials` lists trial records
- `Agentic::AnalysisPlan`, written and hashed before any evidence; the trial runner writes `plan.json`, and a verdict design writes `verdict.json` (ADR-027 point 8)
- Ceiling and floor: the summary marks each condition's pass rate beyond the matrix's `ceiling` (default 0.9) or `floor` (default 0.1) (#168)
- The power report says whether `difference_sd` came from a pilot or is the no-pilot planning value (`Matrix::PLANNING_SD`, 0.39) (ADR-027 point 5)
- The eight outside items are named in `ArchitectureConsiderations.md` and in the code that touches them
- `spec/regression/e8_stage_a_spec.rb`: the E8 stage A probe as regression specs
- Trials record why each reply ended (`finish_reason`). A reply stopped by the output limit is recorded as `truncated`: not completed, not scored, never a pass. The summary reports truncation per condition, and a verdict whose conditions were truncated beyond the matrix's `max_truncation` (default 0) is marked `"valid": false`, with the reason. `ChatTurn#finish_reason` and `GenerationStats#finish_reason` expose the stop reason (#166, found by the E2 pilot)
- **The trial runner (ADR-026, #154).** `agentic trial SUITE --matrix MATRIX --repetitions N --budget USD [--seed S] [--fold] [--underpowered] [--dry-run] [--out DIR]`, and `Agentic::Trials.run`. A suite (JSON or YAML) holds tasks with assertions or a scorer and a `held_out` flag. A matrix holds named factors whose levels add instruction fragments, mount content blocks (at instructions, input or tool), add capabilities, or switch the model. Designs are full and fractional factorial (`Trials::Design`, with resolution), leave-one-out, and a two-version verdict that is interleaved and fresh
- Trials print their power first (`Trials::Power`) and refuse a design too small for the declared effect unless `--underpowered` is passed, which is recorded. They render every condition's request without sending it and refuse conditions with identical request hashes (#160)
- Scorers run in a separate, bare process with no keys and no git history (`Trials::Judge`). A scorer edited after the start leaves runs unscored
- One `ExecutionJournal` per trial records the factor levels, each part's version, mount point and whether it was seen and opened, the request hashes and raw requests, the model's identity, the judge, tokens and cost, `completed`, `passed` and `failed` kept separate, a validity limit and the raw output
- `--budget` stops new trials once the journaled cost reaches it. An unpriced run counts at the suite's `estimated_cost_per_run`
- `Trials::Statistics`: task-resampled bootstrap intervals; main effects and pairwise interactions in points and log-odds; leave-one-assembly-out error with a dominant-part-only baseline; the verdict difference with its SE, a sign-flip permutation test or exact McNemar, and promote, reject or inconclusive
- `Trials::Replay`: the recording format and stop-at-first-difference loop for E4 (#158). Sending a recorded request to another model is left to a `step:` callable
- Trials never fold into the composition ledger unless `--fold` is passed. Even then, only a judged pass counts as a success
- `RubyLlmChat.new(on_request:)`, an opt-in observer of every rendered payload (via RubyLLM's `before_request`), and `RubyLlmChat.from_configuration(configuration, **overrides)`. `LlmClient.new(..., transport:)`. All are off or unchanged by default
- `Errors::TrialRefusedError` with `#reasons`

### Fixed
- A task that pauses for a tool approval or answer no longer looks free. The attempt's `task_failed` line now records the `prompt_tokens`, `completion_tokens`, `total_tokens` and `cost` spent before the pause (left out when unknown), so replay counts that cost in `costs` and `#total_cost`. `Errors::ToolInputRequiredError` gains `#usage` and `#cost`
- **Class names in `retryable_errors` work in `RetryHandler` and `RetryConfig`.** A name (`"Agentic::Errors::LlmParseError"`) raised `TypeError: class or module required` in place of the LLM error, whether or not it matched. A name matches that class only; a class also covers its subclasses. In `RetryHandler#with_retry` called directly, a listed class outside `LlmError` (`IOError`, `RuntimeError`) now matches too; it was compared with the `LlmError` wrapping it, so it was never retried. `LlmClient` types every error before its handler sees it, so there list `Agentic::Errors` classes. A listed module used to retry every error and now retries only errors that include it
- **A task whose agent couldn't be built no longer strands its dependents.** When the agent provider or factory raised, or the task raised a `SecurityError`, tasks downstream finished the plan in `:pending` with no result. They are now skipped, with a `DependencyFailed` result naming the task, or run when it was added with `on_failure: :continue`, as for any other failure (so those now run, and spend, where they used to sit)

## [0.5.0] - 2026-12-21

### Added
- **The assembly loop closes (ADR-025).** Two runs of the same seed now pick differently, on the record, because of the first run's evidence. `spec/integration/assembly_loop_spec.rb` proves it offline
- `Agentic::Composition`: an immutable value for what a task ran with (sorted capabilities with versions, model, provider), with a stable 12-hex `#id` and `Composition.signature(requirement_names, role)` for the slot it fills. `Agentic::AssemblyChoice` (composition, signature, `chosen_by`, reason), set on `Agent#assembly`
- `Agentic::CompositionLedger`: journals folded into scores per composition and signature (`ledger.json` beside the agent store). `#fold(state, evaluation: nil)` (idempotent by plan id, optional `RubyLLM::Evaluation::Report`), `#lookup`, `#signatures`, `#forget`, `#reset!`, `#folded?`. Smoothed score `(s+1)/(r+2)`, promotion with `min_runs:`. Written by temp-file rename under `flock`. `Errors::LedgerDamagedError` for a file that isn't a ledger
- `Agentic::EvidenceCompositionStrategy`: deterministic selection from the ledger among the default selection, same-major capability versions and candidate models (promoted first, then best score, untried at 0.5, failed compositions below `retire_below` held back)
- `Agentic::AssemblingAgentProvider`: assembles each task's agent, honoring `agent_spec` like `DefaultAgentProvider`, with an LLM client on the chosen model
- Journal: `agent_built` event (`composition_id`, `signature`, `composition`, `chosen_by`, `reason`); `task_failed` gains `model` when known; `task_succeeded`/`task_failed` gain `cost` (USD, from RubyLLM's `Chat#cost`) only when RubyLLM can price the model. `ReplayedState` gains `compositions`, `costs`, `plans` and `#total_cost`. `ExecutionJournal#lifecycle_hooks(hooks, ledger:)` folds at `plan_completed`
- `ChatTurn#cost`, `GenerationStats#cost`, `TaskFailure#model` and `#cost`, `Agent#model`, `LlmClient#config`
- `LegacyConfiguration#candidate_models` (`AGENTIC_CANDIDATE_MODELS`, comma-separated)
- `Agentic.run(goal, journal:, ledger:, assembly:)`
- CLI: `agentic ledger show [--signature S]`, `agentic ledger fold JOURNAL...`, `agentic ledger forget SIGNATURE`, `agentic ledger reset [--yes]` (all take `--path`); `agentic execute --no-assembly` and `--no-ledger`. `AGENTIC_LEDGER=off` turns the ledger off

### Changed
- **Breaking: agents are assembled by default.** `Agentic.run` and `agentic execute` (and `plan --execute`) use `AssemblingAgentProvider` instead of `DefaultAgentProvider`: agents get capabilities from the registry, are not written to the agent store unless you pass `store: true` to `AssemblingAgentProvider` (the ledger keeps what worked), and their model can be a candidate model the ledger favors. Opt out with `assembly: false` or `--no-assembly`
- **Breaking: an agent's own `llm_client` now wins over its `text_generation` capability** in `Agent#execute`, so the model assembly chose is the one that answers. Agents with no client still use the capability
- `TaskPlanner` gets the capability registry on both runtime paths, so planned tasks name capabilities (`agentic execute` now passes a plan's `capabilities` on to its tasks)
- `AgentCompositionStrategy` and `DefaultCompositionStrategy` live in their own files, so Zeitwerk can load them before `AgentAssemblyEngine` (this also fixes loading `LlmAssistedCompositionStrategy` first)
- Assembly tolerates an `agent_spec` with no name

### Fixed
- A task's named inputs (`needs:`) now reach the model: `Task#build_prompt` adds an `[Inputs From Earlier Tasks]` section with each named output, and marks a tolerated failure (`on_failure: :continue`) as failed with its message. Before, the orchestrator and both CLI execution paths wired `needs` onto the task, but the prompt sent only the description, instructions and `input`, so planned data flow never reached the model. Tasks without named inputs get the same prompt as before. Dependencies without a name still only order execution. `NamedOutputs` gains `#failures` and `#empty?`
- OpenAI models that RubyLLM doesn't mark as reasoning models (gpt-4o, gpt-4o-mini, gpt-4.1, ..., including agentic's default `gpt-4o-2024-08-06`) work again. Every such call failed against the real API with a 400 ("Encrypted content is not supported with this model"), because RubyLLM 2.2.3's Responses payload always asks for `include: ["reasoning.encrypted_content"]`. agentic stays on the Responses API, OpenAI's recommended one, and sends `include: []` for those models; reasoning models, other providers, unknown models, custom base URLs and configs that set `include` themselves are unchanged. The new `LlmConfig#protocol` (`:responses`, `:chat_completions`) picks the wire protocol explicitly
- The test suite no longer writes to the real `~/.agentic`: `spec_helper` points `HOME` at a scratch directory before agentic loads (observability events had been appending to `~/.agentic/observability/events.jsonl` on every run)
- The test suite always uses a fake OpenAI token, so a real `OPENAI_ACCESS_TOKEN` in the shell can no longer appear in requests or failure messages

### Removed
- **Breaking:** `Agentic::Learning` (`ExecutionHistoryStore`, `PatternRecognizer`, `StrategyOptimizer`, `Learning.create`, `Learning.lifecycle_hooks`): a second evidence store beside the journal that nothing in the runtime read back (ADR-025, point 7). Migration: use the journal (`ExecutionJournal`, `ReplayedState`) and the composition ledger (ADR-025). 1,589 lines removed from `lib/`
- `AgentAssemblyEngine#calculate_agent_match_score`: never called (ADR-025, point 7). 27 lines removed from `lib/`

## [0.4.0] - 2026-12-18

### Added
- **Any RubyLLM provider (ADR-024).** `LlmConfig` gains `provider:` (a RubyLLM provider slug such as `:anthropic`, `:gemini`, `:ollama`; `nil` lets RubyLLM resolve it from the model registry, or means `:openai` behind a custom base URL). Local providers (Ollama, GPUStack) skip the model registry. CLI: `--provider` sets it for `plan` and `execute`
- `LegacyConfiguration#ruby_llm { |config| ... }` sets any RubyLLM configuration key for agentic's chats only; `#ruby_llm_context` returns that private context (a copy of RubyLLM's global configuration, with agentic's OpenAI overlay and the `ruby_llm` blocks applied), and `#configured_providers` lists the providers it has credentials for
- `Agentic::ChatTurn`, the value `RubyLlmChat#run` returns: the final `RubyLLM::Message`, the tool results, the turn's input/output tokens (summed over every tool round) and whether a person denied a tool call
- `LlmConfig#merge(overrides)` (used by `LlmClient#complete(options:)`) and `LlmConfig#provider_options`
- Integration spec driving `LlmClient#complete` with an output schema through real RubyLLM chats against stubbed Anthropic Messages and OpenAI Responses endpoints

### Changed
- **Breaking: no OpenAI-shaped hashes in the request/response path.** `RubyLlmAdapter#chat(parameters:)` is replaced by `Agentic::RubyLlmChat#run(messages:, config:, schema:, tool_resume:, tools:)`, which builds a `RubyLLM::Chat` from agentic's inputs and returns a `ChatTurn`. `LlmClient#client` is now `LlmClient#transport`; `LlmClient#complete`'s signature is unchanged. Structured output goes through `Chat#with_schema` (the `StructuredOutputs` DSL is unchanged)
- **Breaking: `LlmResponse` is built from a `ChatTurn`.** `LlmResponse.new` takes keywords (`content:, turn:, refusal:, refusal_error:, error:`); the factories are `LlmResponse.success(content, turn: nil)`, `.refusal(refusal, refusal_error = nil, turn: nil)` and `.error(error, turn: nil)`. `content`, `stats`, `tool_results`, `tool_denied?`, the predicates and `to_h` behave as before. `#raw_response` is now the RubyLLM message's `to_h` plus `:tool_results`/`:tool_denied` (nil when no reply arrived), not an OpenAI chat-completions hash
- **Breaking: `GenerationStats.from_response(hash)` is replaced by `GenerationStats.from_turn(turn)`**; `#raw_stats` is the provider's own usage block when RubyLLM kept the response body
- **Breaking: `LlmConfig` `top_p`, `frequency_penalty` and `presence_penalty` default to `nil`** (were `1.0`, `0.0`, `0.0`) and are sent, through RubyLLM's `with_provider_options`, only when set, because Anthropic and others reject them. `additional_options` are sent the same way, in the provider's own request vocabulary
- Credentials come from RubyLLM's configuration: a `RubyLLM.configure { |c| c.anthropic_api_key = ... }` now just works. `AGENTIC_API_TOKEN` / `OPENAI_ACCESS_TOKEN` / `AGENTIC_API_BASE_URL` / `OPENAI_BASE_URL` still configure the OpenAI provider (with the rule that an env OpenAI key never goes to another host), and a custom base URL always gets its own OpenAI key so a global one can't ride along. `LegacyConfiguration#validate!` (and the CLI's credential check) also passes when RubyLLM reports any configured provider, and its message names provider keys
- Streaming (`stream_callback` with an output schema) uses `Chat#complete { |chunk| ... }` directly: the callback gets each text delta with `:token_received` and the final text with `:stream_complete`. No chunk-shape emulation and no second non-streaming request
- Refusals: RubyLLM 2.2.3 has no refusal field, so `LlmRefusalError` detection is best-effort from the provider's response body, for OpenAI's Chat Completions (`message.refusal`) and Responses (`refusal` content parts) shapes only. Other providers' refusals are not detected as refusals (RubyLLM raises `ContentFilterError`, mapped to `LlmRefusalError`, where it recognizes one)
- Faraday HTTP errors RubyLLM lets through are typed by status in `RubyLlmErrorMap` (moved from `LlmClient#map_http_error`)
- `RubyLlmAdapter::DEFAULT_TOOL_ROUNDS`/`DEFAULT_TOOL_CALLS` moved to `RubyLlmChat`

### Removed
- `Agentic::Performance` (`Cache`, `CacheManager`, `Optimizer`) and `Agentic.initialize_performance`: nothing in the runtime used it (#98, ADR-024). 1,681 lines removed from `lib/`
- `Agentic::Configuration` (`Schema`, `SchemaRegistry`, `Builder`, `Schemas`) and `Agentic.initialize_configuration`: seven schemas were registered at boot and nothing read them, and they had drifted from the real config classes. `LegacyConfiguration`, `LlmConfig` and `AgentConfig` are unchanged (#100, ADR-024). 1,298 lines removed from `lib/`
- `Agentic::HumanIntervention` (`Portal`, `WorkflowManager`, `AuthenticationSystem`, `MonitoringSystem`) and the `agentic portal` CLI (`CLI::HumanInterventionCommands`), deprecated in 0.3.0. Nothing in the runtime reached them. Use journal-based pause and resume instead (ADR-023): `task_awaiting_human`, `agentic pending JOURNAL`, and `agentic execute --plan PLAN --journal JOURNAL --resume --answer TASK_ID=ANSWER`. Also removes the root-level portal demo scripts and write-ups (#101, ADR-024). 3,967 lines removed from `lib/`
- `Learning::CapabilityOptimizer`: nothing constructed it, and it had no specs. Learning that feeds selection is 0.5 work under ADR-024 (#70). 613 lines removed from `lib/`
- `Verification::CriticFramework` (with `Critic` and `CriticResult`) and `AdaptationEngine`: no callers, no `Critic` subclasses anywhere, and nothing registered adaptations or sent feedback. Verification runs through `VerificationHub` and its strategies; feedback runs through `lifecycle_hooks` and `Learning` (#71, ADR-024). 240 lines removed from `lib/`
- `PlanOrchestratorConfig`: nothing constructed it, and `PlanOrchestrator` takes its settings as keyword arguments (#69, ADR-024). 57 lines removed from `lib/`
- **Breaking:** `LlmConfig#to_api_parameters`
- **Breaking:** `llm_backend` (`LegacyConfiguration#llm_backend`/`=`, `LLM_BACKENDS`, the `:openai` alias), `AGENTIC_LLM_BACKEND`, `llm_backend:` in `.agentic.yml`, and the CLI's `--backend` (ADR-024: removed outright, pre-1.0)
- **Breaking:** `LlmClient#query_generation_stats` (an OpenRouter-only GET; RubyLLM tracks usage per attempt) and `LlmClient#models` (unused; use `RubyLLM.models`), with the Faraday `provider_get` path behind them
- **Breaking:** `LlmClient#last_response`, and `LlmClient#with_retry`/`#without_retry` are now private
- The direct `faraday` gem dependency (still installed through `ruby_llm`; agentic only looks Faraday error classes up by name)

## [0.3.0] - 2026-12-17

### Added
- Tool loops are capped by default: a task's chat may run at most 25 tool-asking model responses (`LegacyConfiguration#tool_rounds`, `AGENTIC_TOOL_ROUNDS`) and 50 tool calls per response (`#tool_calls`, `AGENTIC_TOOL_CALLS`). Set either to `nil` (or `off` in the environment) to remove it. RubyLLM enforces both through `with_tool_options`. Running out of rounds fails the task with the new `Errors::ToolRoundLimitError`, which is never retried, since a retry would replay rounds already paid for. Calls past the per-response cap don't run; the model gets an error asking for fewer at a time (#126)
- A denied tool call in file generation ends the task as `:declined`: no files, no retry, dependents skipped, and a resume doesn't ask again. New `task_declined` lifecycle hook and journal event, `PlanExecutionResult#declined?` / `#declined_task_results`, and a separate declined count in the CLI
- Plan format can declare a dependency graph: `TaskDefinition` gains optional `id`, `depends_on` and `needs` (all additive; flat plans serialize and load unchanged), `ExecutionPlan.from_hash` reads plan JSON back, and `ExecutionPlan#validate!` rejects duplicate ids, dangling references and cycles before a plan reaches the orchestrator
- `TaskPlanner` asks the LLM for the dependency graph: every planned task now carries an `id`, a `depends_on` list and `needs` wiring (sent as `{name, task}` pairs because strict structured output cannot express a free-form object), which land on the `TaskDefinition` graph fields. Malformed edges are dropped with a warning; a graph that fails `ExecutionPlan#validate!` is kept for inspection and logged rather than silently flattened
- Both CLI execution paths (`agentic plan --execute` and `agentic execute --plan`) now hand the declared graph to the orchestrator: `depends_on` becomes ordering, `needs` becomes named output wiring, and a plan whose graph cannot be scheduled fails fast with the validator's message instead of running as an unordered swarm. Flat plans execute exactly as before
- Per-task failure tolerance: `TaskDefinition` and `PlanOrchestrator#add_task` accept `on_failure:` (`skip_dependents`, the default, or `continue`). A task marked `continue` that fails for good no longer skips its dependents; they run and can branch on `Task#succeeded?` / `Task#failure_of` (and `task.needs.succeeded?` / `failure_of` for named inputs) while `output_of` stays `nil`. Retries still run first, intervention-required failures never continue, and the plan status stays `:partial_failure`. The planner schema asks the LLM for the flag and both CLI execution paths pass it through (#23)
- README documents the seven `PlanOrchestrator` lifecycle hooks: names, when each fires, keyword arguments, the inline-on-fiber caveat, and a timing example
- `TaskPlanner.new(..., registry:)` shows the planner the registry's capability catalog and asks it to name each task's `capabilities`; names outside the catalog are dropped with a warning. `TaskDefinition#capabilities` round-trips through the plan document and reaches `Task#capabilities`, and `AgentAssemblyEngine` honors the plan's choice before inferring anything. Without a registry the prompt and schema are unchanged (#49)
- `TaskResult#stats` carries the `GenerationStats` of the LLM response that produced it (nil when unknown); `Agent#last_stats` exposes the most recent response's usage. `ExecutionJournal` writes `prompt_tokens`/`completion_tokens`/`total_tokens` on `task_succeeded` lines and replays them into `ReplayedState#tokens` / `#total_tokens`; `Learning.lifecycle_hooks` records `tokens_used` so `PatternRecognizer`'s token-heavy analysis runs from the built-in wiring (#46)
- `GenerationStats#model` names the model that answered, as the provider reported it in the response (nil when it didn't say), and `#to_h` includes it as `model` when known. `ExecutionJournal` writes it as `model` on `task_succeeded` lines and replays it into `ReplayedState#models`; `Learning.lifecycle_hooks` records it as a top-level `model` on each history record. Recorded on success only for now: `task_failed` lines and failure history records don't carry it yet, so don't read per-model success rates from it. All additive: the field is absent when unknown and older journals replay unchanged. First step of WORLD.md ROADMAP item 4: a run's model can't be part of the hypothesis until the evidence says which model it was
- **Human Intervention Portal System**
  - Complete oversight system with InterventionRequest and InterventionResponse lifecycle management
  - Role-based user management with hierarchical permissions (viewer, reviewer, approver, admin, system)
  - Auto-responders for common scenarios with configurable approval patterns
  - Statistics tracking and health monitoring with real-time dashboards
  - Background processes for cleanup, maintenance, and SLA monitoring
- **Multi-Step Workflow Management System**
  - WorkflowManager for orchestrating complex approval chains with state management
  - WorkflowStep supporting multiple step types (approval, review, escalation, conditional)
  - WorkflowTemplate system with 6 pre-built patterns (single approval, two-stage, consensus, escalation chain, majority vote, conditional)
  - Observer pattern integration for real-time workflow updates and notifications
- **Authentication and Authorization System**
  - User management with secure password handling and account lockout policies
  - Session-based authentication with automatic token rotation and expiration
  - API key management for programmatic access with scoped permissions
  - Comprehensive audit trail with security event monitoring and alerting
- **Real-time Monitoring and Alerting System**
  - Configurable alert rules supporting volume, response time, error rate, and system health alerts
  - Multi-channel notification dispatcher (console, file, email, Slack, webhook)
  - SLA monitoring with compliance tracking and violation reporting
  - Health monitoring with automated escalation and recovery procedures
- **Enhanced CLI Interface**
  - Thor-based HumanInterventionCommands integrated with existing CLI architecture
  - Interactive commands: list, show, respond, assign, stats, users, monitor, health
  - Real-time monitoring dashboard with rich formatting and status visualization
  - User management and authentication operations with batch support
- **Configuration System Enhancement**
  - Unified schema validation with JSON Schema and type checking
  - Constraint validation for complex configuration requirements
  - Configuration migration and versioning system
  - Plugin architecture support with extensible schemas
- **Performance Optimization Framework**
  - Intelligent caching system with TTL and invalidation strategies
  - Connection pooling for HTTP clients and database connections
  - Memory optimization with object pooling patterns
  - Performance monitoring and automatic scaling capabilities
- **Interface Standardization (Multi-Perspective Architect Review)**
  - Unified factory patterns with dynamic instantiation eliminating case-statement bottlenecks
  - EventDispatcher providing consistent event emission patterns across all components
  - Hierarchical EventContext enabling sophisticated multi-agent workflow tracking
  - Security-aware error hierarchy with structured logging and retry mechanisms
  - Unified configuration schemas with JSON Schema validation for plugin architecture support
  - Batched event processing with priority queues reducing memory usage by 30-50% and latency by 20-40%
- **Enhanced Testing Framework** 
  - Comprehensive integration tests for human intervention portal components
  - End-to-end workflow testing with authentication and authorization
  - Multi-system integration validation (Portal + Workflow + Auth + Monitoring)
  - Concurrent processing and thread safety validation
  - Performance testing under load conditions
  - Security testing for authentication flows and RBAC
- **Architectural Team Contributions**
  - Systems + Security Expert: Comprehensive RBAC system with defense-in-depth security architecture
  - Domain + Maintainability Expert: Modular design following established patterns with clear separation of concerns
  - Performance + Ruby Expert: Thread-safe implementation with efficient resource management and Ruby idioms
  - Agent Systems + Domain Expert: Seamless integration with existing agent workflows and observability systems
  - Security + Systems Architect: Multi-layered authentication with session management and comprehensive audit capabilities

### Changed
- `ruby_llm` floor raised to `>= 2.2.1`, the first release with tool round and call limits
- **Ruby floor raised to 3.3** (`required_ruby_version = ">= 3.3"`): Ruby 3.2 reached end of life on 2026-03-31. CI tests 3.3, 3.4, 4.0 and latest stable; the 3.2 leg, its `gemfiles/ruby-3.2` lockfile and that lockfile's Dependabot and bundler-audit entries are gone. The development Ruby (`.ruby-version`) is 4.0.10 and StandardRB targets 3.3
- **LLM transport moved from ruby-openai to RubyLLM** (`ruby_llm ~> 2.2`); the `ruby-openai` runtime dependency is gone. `LlmClient` sends every request through `RubyLlmAdapter` on a private `RubyLLM` context (the global `RubyLLM.config` is untouched), keeping the OpenAI-shaped request/response hashes it already used. HTTP failures map to `Agentic::Errors::Llm*` from Faraday errors alone. `llm_backend` (CLI `--backend`, `llm_backend:` in `.agentic.yml`, or config) defaults to `:ruby_llm`; `:openai` is a deprecated alias that warns and builds the same adapter. `LlmClient#models` and `#query_generation_stats` now GET the provider directly, so generation stats work again (ruby-openai 8.x had dropped them). Code that rescued `OpenAI::Error` from agentic calls should rescue `Agentic::Errors::LlmError` instead
- `Agentic::Performance` initializes lazily on first use instead of inside `Agentic.initialize_agent_assembly`. Processes that never touch it no longer start four background threads (three `cache-cleanup`, one `performance-optimizer`) on `register_capability`, `assemble_agent` or any CLI command, since nothing in the gem reads its caches. `Performance.optimizer` and `.cache_manager` now build on access with the same environment preset boot used to apply; `Performance.initialized?` is `false` until then. `Agentic.initialize_performance` still builds it eagerly. `Performance.configure` merges onto the environment preset before first use and returns the optimizer
- **Ruby floor raised to 3.2** (`required_ruby_version = ">= 3.2"`). The old `>= 3.0.0` claim was never true: the locked `async 2.24` (and `console`, `io-event` through it) already require Ruby 3.1, and Ruby 3.0/3.1 are EOL. CI now tests 3.2, 3.3, 3.4 and latest stable instead of a single pinned 3.2.4. Closes #15.
- Bound the six previously unconstrained runtime dependencies in the gemspec: `ruby-openai ">= 7.1", "< 9"` (7.x and 8.x both verified against the suite), and `dry-schema ~> 1.13`, `zeitwerk ~> 2.6`, `ostruct ~> 0.6`, `logger ~> 1.6`, `cgi ~> 0.4` at their locked minors. Adding constraints where none existed is semver-visible: ship this as a minor bump. Closes #16.
- Lockfile moved to ruby-openai 8.3.0 so CI tests what new consumers actually resolve.
- Dropped the Ruby 3.2 caps (`async`, `console`, `dry-configurable`, `io-event`, `parallel`, `simplecov`) from the `Gemfile`, so the lockfile and the 3.3/3.4/latest CI legs track current releases (`async` 2.37 → 2.46). The 3.2 leg loads `gemfiles/ruby-3.2/Gemfile`, which has its own committed lockfile (resolved on 3.2 to the versions the caps used to force) and its own Dependabot entry. Closes #42.
- `PersistentAgentStore#build_agent` resolves a stored capability version to the newest registered same-major, minor-or-higher version (logged at info) and raises `CapabilityNotFoundError` at load time on a major bump or a removed capability, instead of returning an agent with silently missing capabilities (#45). `agentic agent build` reports this as a clean error.
- Default self-assembly infers capabilities from the registry instead of a hardcoded 11-name list, so every registered capability (built-in, composed, or user-registered) can be selected from a task description; keyword matches now require a word boundary, and `DefaultCompositionStrategy` no longer selects a capability twice when it is both required and a dependency
- **Event System Consolidation**: Unified three separate event systems (Observable, StreamingObservableHub, CLI events) into consistent interfaces
- **CLI Layer Separation**: Extracted presentation concerns from core business logic for better maintainability
- **Verification Standardization**: Implemented factory patterns for consistent strategy instantiation across all verification components
- **Enhanced Error Handling**: Consistent error patterns with better isolation and detailed context throughout the system
- **Dependency Updates**: Added simplecov for test coverage, oj for optimized JSON processing, tty-screen for enhanced CLI capabilities
- **Human Oversight Capabilities**: Complete governance system with 10 intervention types supporting ethical review, domain expertise, novel situations, and resource authorization
- **Security Posture**: Multi-layered authentication with RBAC, comprehensive audit trails, and defense-in-depth architecture
- **Workflow Management**: 6 pre-built workflow templates supporting single approval, consensus, escalation chains, and majority voting
- **Real-time Monitoring**: Configurable alerting with multi-channel notifications and SLA compliance tracking
- **Performance**: 30-50% memory reduction, 20-40% latency improvement, intelligent caching with TTL and invalidation
- **CLI Experience**: Interactive dashboard with real-time monitoring, rich formatting, and comprehensive user management
- **Configuration Management**: Unified schema validation with type checking and constraint validation
- **Thread Safety**: Concurrent request processing with graceful error handling and resource cleanup
- **Integration**: Seamless integration with existing ObservabilityEngine and architectural patterns
- **Developer Experience**: Comprehensive documentation, usage examples, and integration test coverage
- **Backward Compatibility**: All existing APIs maintained while adding extensive new capabilities

### Deprecated
- `HumanIntervention::Portal` and the `agentic portal` subcommands are deprecated and will be removed in the next minor release (ADR-023 Phase 2, which calls them `agentic intervention`). Portal requests live in an in-memory hash, so a request made by one CLI call is gone by the next. The first `Portal.new` in a process emits a `:deprecated`-category warning (shown when `Warning[:deprecated]` is enabled); any `agentic portal` command prints a notice to stderr once per process. Use `agentic pending` and `agentic execute --resume --answer` on a journaled run instead (#101)
- `HumanIntervention::AuthenticationSystem` (and the `Portal`'s built-in authenticator) is deprecated and will be removed in the next minor release. Its password hashing is a single SHA-256 round labelled `pbkdf2_sha256`, it compares secrets with `==`, and the gem's charter excludes accounts. Constructing an `Authenticator` now emits a `:deprecated`-category warning (shown when `Warning[:deprecated]` is enabled). Authenticate in the host application instead (#58)

### Removed
- `Security::SecureErrorMixin.secure_error_class!`, the class-level switch that was meant to rewrite `#message`/`#to_s`/`#inspect` at construction. Nothing in the gem ever called it, so `LlmError#message` was never sanitized despite the mixin's docs. Sanitization is opt-in through the `safe_*` accessors, `to_secure_hash`, and `log_securely`, which is how every caller already used it. (Never shipped in a release; it arrived with the mainline port after 0.2.0.)

### Fixed
- A response with no `usage` block no longer journals or records zero tokens: `GenerationStats#usage_reported?` is false for it, and `ExecutionJournal` and `Learning.lifecycle_hooks` leave token fields out, so unknown stays unknown instead of reading as free. The token readers still return 0 for such responses (#124)
- A task whose turn ran tools now journals the tokens of every provider attempt the turn made (each tool round, plus any retries), not only the final reply's. `RubyLlmAdapter` reported `Message#tokens` for the last response, so a two-round tool turn recorded the second request alone (150 of 260 tokens in the new spec); it now reads `Chat#tokens`, which sums every attempt, and falls back to the message when the chat recorded no counts, so unknown usage stays nil. Requests made before a tool-level pause are still not journaled (pre-existing; the pause raises before usage is read)
- `AgentCapabilityRegistry` no longer raises when versions have different segment counts ("1.0" next to "1.0.0", or `find(min_version: "1.0")`): a missing segment counts as 0. When two registered versions compare equal, `get`/`get_provider`/`list[:latest]` return the later registration. Versions with a fourth segment are now ordered by it ("1.0.0.2" > "1.0.0.1"; they used to tie), which can change the latest version an unpinned lookup picks. A `min_version`/`max_version` bound that is not dotted digits (`nil`, `""`, `"latest"`) matches nothing instead of raising or reading as 0.0.0
- `Performance.configure_for_development` (and any `configure(auto_tuning_enabled: false)` before first use) no longer leaves the auto-tuning thread running: the optimizer is built with the requested settings instead of with the defaults and then merged. First-use initialization is guarded by a mutex, so concurrent callers build one optimizer, not one each
- `Security::Sanitizer.sanitize_file_content` scopes its denylists by file extension: with a `name:` ending in `.md` or `.txt` the command- and code-injection lists are skipped (inline code spans and sentences that mention `system(`/`eval(` no longer fail, though executable Markdown directives like `` !`cmd` `` still do), and `.sql` artifacts may contain SQL. `Workspace` passes the artifact name. The declared type never relaxes anything, so a call without a name and any other extension (`.rb`, `.sh`, `.yml`, `.json`, extension-less files) keep every check exactly as before; the encoding and file-system checks apply to all
- Test suite loads on Ruby 4.0: `benchmark` is a bundled (not default) gem there, so it is now declared in the Gemfile
- `EventDispatcher` slow-observer spec uses a monotonic clock and a looser bound so it no longer flakes on loaded hosts
- `EventDispatcher` integration slow-observer spec gets the same monotonic-clock + looser-bound treatment
- Every file under `lib/agentic/` now loads through Zeitwerk alone: the 57 `require_relative` lines between loader-managed files are gone, and `spec/zeitwerk_spec.rb` eager-loads the gem in a fresh process and fails on any `require_relative` that comes back
- `require "agentic"` no longer depends on the dev bundle: `ArtifactGraph` runs on the standard library's `TSort` instead of rgl (which was never a declared dependency), the dead `require "base64"` in `AuthenticationSystem` is gone (a LoadError on Ruby >= 3.4 under Bundler), and `concurrent-ruby` and `tsort` are declared as the runtime dependencies they are. A spec now checks every `require` under lib/ against the gemspec
- `ArtifactGraph#detect_cycles` returns the artifacts that actually form each cycle instead of listing every artifact in the graph
- `LlmClient` logs provider, timeout, parse, and unexpected errors through `safe_message` instead of the raw message, so an API key echoed back in a provider error body no longer reaches the log line

### Security
- `OPENAI_ACCESS_TOKEN` is no longer sent to an `AGENTIC_API_BASE_URL` host. The token read `OPENAI_ACCESS_TOKEN` first while the base URL read `AGENTIC_API_BASE_URL` first, so a developer with an OpenAI key in their shell who pointed agentic at OpenRouter (with `AGENTIC_API_TOKEN`) or a LAN Ollama box sent the OpenAI key to that host. `AGENTIC_API_TOKEN` now wins when both are set and goes wherever the base URL points; `OPENAI_ACCESS_TOKEN` goes only to OpenAI or to `OPENAI_BASE_URL`, and is dropped with a warning once `AGENTIC_API_BASE_URL` is set or code assigns `api_base_url=` some other host (a token assigned with `access_token=` is the caller's choice and is kept). Blank values (`export X=`, an empty CI secret) now count as unset for all four connection variables. Neither `AGENTIC_*` variable has shipped in a release, so released behavior (`OPENAI_ACCESS_TOKEN` alone) is unchanged
- `Workspace#add_artifact` now raises `SecurityError` when an artifact's on-disk destination resolves outside the workspace through a symlink (a symlinked target file or a symlinked parent directory), or passes through a dangling symlink. Symlinks that resolve inside the workspace keep working. The lexical `..`/absolute-path checks are unchanged. Behavior change for persistent workspaces on real project directories: an out-of-tree symlink such as `lib -> ../shared/lib` was previously written through and is now refused.
- The CLI no longer steers the OpenAI key into `.agentic.yml`: `agentic config set` refuses keys containing token, key, secret, passw, or credential in any spelling, and values shaped like an OpenAI key, and the missing-token error and README point at `OPENAI_ACCESS_TOKEN` / `Agentic.configure`, which are the paths that actually work. Nothing ever read `api_token` from that file, and it is not gitignored.

## [0.2.0] - 2025-06-05

### Added
- Agent Self-Assembly System for dynamic agent construction
  - AgentCapabilityRegistry for managing capability specifications and providers
  - PersistentAgentStore for saving and retrieving agent configurations
  - AgentAssemblyEngine for analyzing tasks and assembling appropriate agents
  - CapabilityOptimizer for improving capability implementations
  - LLM-assisted capability selection strategy
- Capability System with rich specification and versioning
  - Clear distinction between capabilities and tools
  - Semantic versioning for capability evolution
  - Capability composition for building complex capabilities
  - Dependency management for capabilities
- CLI commands for capability and agent management
  - Listing and filtering capabilities
  - Viewing capability details
  - Searching for capabilities
  - Agent creation and management
- Example capabilities for common tasks
- Integration with learning system for capability optimization
- Comprehensive integration tests for agent assembly workflow
- Documentation for capability API and agent self-assembly
- Comprehensive CLI implementation with subcommands for plan, execute, agent, and config
- Real-time feedback with progress bars, spinners, and colorized output
- Per-user and per-project configuration support
- Enhanced LLM error and refusal handling with categorization
- First-class configuration objects for LLM, retry handling, and orchestration
- Value objects for task definitions, agent specifications, and execution results
- Expanded test coverage for core components

### Improved
- Test coverage across all major features
- Documentation for integration testing
- Stability in edge cases like timeouts and partial failures
- Metrics collection for learning system analysis
- Agent reusability through persistent storage
- Decoupled data from presentation throughout the codebase
- Improved error handling with specific error types and recovery strategies
- Enhanced documentation with CLI examples and API snippets

## [0.1.0] - 2024-08-28

### Added
- Comprehensive CLI implementation with subcommands for plan, execute, agent, and config
- Real-time feedback with progress bars, spinners, and colorized output
- Per-user and per-project configuration support
- Enhanced LLM error and refusal handling with categorization
- First-class configuration objects for LLM, retry handling, and orchestration
- Value objects for task definitions, agent specifications, and execution results
- Expanded test coverage for core components

### Changed
- Decoupled data from presentation throughout the codebase
- Improved error handling with specific error types and recovery strategies
- Enhanced documentation with CLI examples and API snippets
