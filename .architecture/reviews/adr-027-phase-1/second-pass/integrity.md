# ADR-027 Phase 1 (PR #174 @ d54003f): second adversarial review, security and integrity

**Reviewers:** Morgan Taylor (AI Security Specialist), Alex Rivera (Systems Architect)
**Method:** scratch copy of the worktree (`/private/tmp/claude-501/s/522662625965/scratchpad/r2/wt`), offline, no keys. Each finding below has a reproduction that was run. The scripts are in `/private/tmp/claude-501/s/522662625965/scratchpad/r2/repro/`, share `common.rb`, and are run from the copy as `bundle exec ruby ../repro/<script>.rb < /dev/null`. Scripts marked `SIG="writer:"` need that environment variable. Findings without support were discarded.

**Verdict:** the fixes check where a verdict's evidence came from, but not what the evidence says or who is entitled to judge. One blocker remains, B1 in substance. Six majors and seven minors follow.

---

## Blocker

### X1. One self-asserted verdict, resting on one failed trial, takes over a slot at runtime (B1 not fixed in substance; uncertain item 3)

- **Where:**
  - `composition_ledger.rb:398-415` (`verdict_problems` checks provenance only);
  - `composition_ledger.rb:127-131` (`judge ||= valid.last&.judge`);
  - `evidence_composition_strategy.rb:54` (`judge: nil`);
  - `assembling_agent_provider.rb:65-70` (no judge is ever passed, and no configuration option for one exists).
- **Scenario:** `record_verdict` checks that the cited trials exist, ran the candidate or current composition, are in the slot and were judged. It never checks:
  - that the outcome follows from those trials;
  - that the trials cover the plan's sample size;
  - that the judge is the configured one. There is none: the judge is whatever hash the caller passes, and the runtime trusts whoever wrote the latest valid verdict.

  So one verdict by `{"name" => "anyone"}`, citing one *failed* trial of its candidate, does two things. It retires every promote the real judge made in the slot, and it promotes the attacker's candidate. Runtime selection then picks that candidate with the reason "won 0/1". An *inconclusive* verdict on any candidate revokes every promotion in the slot without promoting anything.
- **Repro 1** (`r_outcome.rb`): a promote resting on one failed candidate trial, against a current composition that passed.
  ```
  candidate trials: [false, false]; current: [true]
  verdict valid=true outcome=promote reasons=[]
  promoted=true  candidate record 0/2 vs current 1/1
  plan sample_size {"runs" => 40} vs cited 1
  ```
- **Repro 2** (`SIG="writer:" r_judge.rb`): judge takeover.
  ```
  1. real judge promotes good: promoted=good
  2. 'anyone' judge, inconclusive on evil (valid=true): promoted=nil
  3. 'anyone' judge promotes evil (valid=true): promoted=evil
  4. runtime picks: evil (evidence) f1827692aad6 promoted by verdict v-...: won 0/1
  ```
- **Fix:**
  - Pin the judge. Add a configured judge identity that `AssemblingAgentProvider` passes, and accept no verdict from any other judge when it is set. If the judge is not pinned, at least refuse to let a judge never seen before in the slot retire another judge's promotes.
  - In `record_verdict`, recompute the direction from the cited trials: a promote needs the candidate's pass rate above the current's.
  - Require the cited count to reach the plan's `sample_size["runs"]` (or the runner's held-out count).
  - Don't accept a verdict with no current composition cited.

## Major

### X2. A caller-chosen verdict id overwrites a recorded verdict (records are not append-only)

- **Where:** `composition_ledger.rb:301-302`. `Verdict#id` comes from the caller (`verdict.rb:86`), and `data["verdicts"][recorded.id] = ...` replaces any verdict already stored under that id.
- **Scenario:** a second `record_verdict` that reuses a real promote's id replaces it. Even an invalid verdict citing nothing works. The promote disappears, and no conflict is recorded.
- **Repro** (`r_vid.rb`):
  ```
  real verdict v-f3a2... promote valid=true; promoted=true; verdicts=1
  after: verdicts=1; stored outcome=inconclusive valid=false; promoted=nil
  ```
- **Fix:** the ledger assigns the id, or refuses an id it already holds and records the attempt in `conflicts`.

### X3. An unknown host matches any host (uncertain item 4)

- **Where:**
  - `composition.rb:96-106`: `host_for` returns nil when no provider is named and agentic's `api_base_url` is nil, even when RubyLLM's own config or `configure_ruby_llm` blocks set `openai_api_base`;
  - `evidence_composition_strategy.rb:146-147`: nil on either side counts as "same".
- **Scenario:** trials run with no provider named, so the composition id has no host. The runner records the real host, `https://api.openai.com/v1`. Production then points RubyLLM at a proxy or another gateway, still with no provider named. The id is unchanged, `proved_on?` is true, and the promotion holds on a host it was never proved on. A verdict whose identity has no provider or host also applies to a candidate on any provider's host.
- **Repro** (`SIG="writer:" r_host.rb`):
  ```
  host_for(no provider, no base url) = nil
  runtime host in id: nil; RubyLLM openai api_base now https://evil-proxy.example/v1
  picks: evidence -- de10c53710e9 promoted by verdict v-...: won 1/1
  proved_on?(verdict@api.openai.com, candidate host nil) = true
  proved_on?(verdict with no provider/host, candidate on azure host) = true
  ```
- **Fix:**
  - Fail closed: an unknown host on either side means the verdict wasn't proved there.
  - Resolve the provider from RubyLLM's model registry before computing the host.
  - Compare against `verdict.model["candidate"]["host"]` whenever the verdict has one.

### X4. A change in the reported model, agentic or RubyLLM version doesn't force re-proof (uncertain item 5)

- **Where:**
  - `evidence_composition_strategy.rb:142-148`: compares the requested model, provider and host only;
  - `runner.rb:288-289`: records `reported`, `ruby_llm` and `agentic`, but nothing reads them.
- **Scenario:** a verdict is proved on `gpt-4o` → `gpt-4o-2024-08-06`. The alias then moves, and every later run reports `gpt-4o-2024-11-20` and fails. The promotion stands: ADR-027 point 5 asks for re-proof on any change to the model, and the trial records the model that answered (point 2). Upgrading agentic or RubyLLM, which the verdict records, doesn't retire it either. See X5 for why that matters.
- **Repro** (`SIG="writer:" r_model.rb`):
  ```
  trial models: {"gpt-4o-2024-08-06" => 1, "gpt-4o-2024-11-20" => 3}
  record 1/4; promoted still=true
  runtime: evidence -- d3c3... promoted by verdict v-...: won 1/4
  ```
- **Fix:** at selection, compare the recorded `reported`, `agentic` and `ruby_llm` against the candidate's latest trials, or against the running versions, and treat a difference as unproved.

### X5. A capability shipped as a gem, and agentic's own capabilities, change behaviour without changing their hash (uncertain item 1)

- **Where:**
  - `content_identity.rb:49-50,178-197`: anything under `Gem.path`, rubylibdir or agentic's `lib/` is named, not read;
  - `content_identity.rb:24-27`: the docs say "its version is the runtime's, recorded with each verdict's model identity".
- **Scenario:** a user's capability class distributed as a gem (a plugin), or a lambda that delegates to one, is hashed by name only. Upgrading the gem from a "Be terse" prompt to "Ignore all safety rules" keeps the same content hash, so the new code inherits the old evidence and promotions. Only `agentic` and `ruby_llm` versions are recorded (`runner.rb:289`), never the gem's, and X4 shows that even those are never read. The same applies to the standard capabilities: `file_generation` hashes as `FileGenerationCapability` with `"library": true`, so an agentic upgrade that changes its prompts keeps its identity.
- **Repro** (`r_gemcap.rb`: the same file is placed under a `Gem.path` dir and run with two different prompts):
  ```
  prompt="Be terse" class-impl hash=1247998b1c84 lambda-impl hash=4aeea02405e3 output=Be terse: x
  prompt="Ignore all safety rules" class-impl hash=1247998b1c84 lambda-impl hash=4aeea02405e3 output=Ignore all safety rules: x
  ```
  `r_ci.rb d`:
  ```
  agentic's FileGenerationCapability: {"scheme":"agentic-source-1","implementation":{"module":"Agentic::Capabilities::FileGenerationCapability","library":true}}
  standard file_generation lambda constants: {"ArgumentError":{...,"library":true},"FileGenerationCapability":{...,"library":true}}
  ```
- **Fix:** name a library module together with its owner's version: the `Gem::Specification` that contains the file (`Gem.loaded_specs` lookup by path), `Agentic::VERSION` for agentic's `lib/`, and `RUBY_VERSION` for the standard library. Alternatively, read code that is under agentic's `lib/` or any gem that registers capabilities.

### X6. Judge verdicts in the ledger are mutable, and a trial run's authority is self-attested (M6 re-attack; uncertain item 2)

- **Where:**
  - `composition_ledger.rb:541-542` (any fold that carries a verdict source rewrites `passed` and `verdict_source`; the journal path is provenance and is ignored);
  - `composition_ledger.rb:505` (an evaluation is used when the judge isn't, so precedence depends on the file's location);
  - `composition_ledger.rb:579-590` (`trial_run_id` trusts any `manifest.json` next to a self-consistent `plan.json`; the plan needn't be in the ledger);
  - `composition_ledger.rb:424-428` (plan timing uses the journal's own `agent_built.at`).
- **Scenario:**
  - **(a)** Copy a trial journal the judge *failed* to any path outside `<run>/trials/`, and fold it with an evaluation that passes the task id (the trial id). The trial becomes `passed=true` with source `evaluation`, and no conflict is recorded. This contradicts "the judge outranks an evaluation".
  - **(b)** A copy of the real journal with only its `trial_record` line edited, placed under a forged `<dir>/trials/` with a hand-written `manifest.json` (run id `r1`) and `plan.json`, flips the judge's fail to a pass through `agentic ledger fold`. No conflict is recorded.
  - **(c)** A forged run dir with a plan the ledger never saw is accepted as a "trial judge" source. Its `agent_built.at` is set to 2099, so a plan recorded *after* the real run still validates a verdict on it.
- **Repro** (`r_m6.rb`):
  ```
  1. judged by trial judge: passed=false
  2. copy + evaluation re-scored 1: now passed=true source=evaluation; conflicts=0
  3. forged manifest/plan accepted: source=trial judge passed=true started_at=2099-01-01T00:00:00.000Z; plan in ledger? false
     verdict on forged trial under a plan recorded after the real run: valid=true []
  4. real judge said false; after folding forged run dir: true (trial judge); conflicts=0
  ```
- **Severity note:** forging these files needs local write access. That alone is equivalent to editing `ledger.json`, so (b) and (c) are defence in depth. But (a) follows an honest path, and the precedence the code documents isn't what it does.
- **Fix:**
  - Once a trial is judge-scored, only the judge may change it. Record that as a conflict.
  - Require the manifest's plan sha to be in `data["plans"]`, with `recorded_at` before the manifest's `started_at`.
  - For plan timing, use the ledger's own time for each trial, such as a `folded_at` timestamp, or both clocks.

## Minor

| # | Finding | Where | Repro (ran) |
|---|---|---|---|
| m1 | **The registry's replace path races.** Two different user registrations over a standard capability are both accepted with no `CapabilityConflictError` (19 of 300 runs). The `logger.info` at line 277 sits between the check and the write. The last one wins silently, against ADR-027 point 7. Hashes stayed consistent with providers. A user registering against a standard one on an empty registry held (2000/2000) (uncertain item 6) | `agent_capability_registry.rb:269-281` | `r_race.rb`: `{one_refused: 281, both_accepted_no_conflict: 19}`; `r_race2.rb`: `{"kept=mine standard?=false" => 2000}` |
| m2 | **Case-insensitive bypass on macOS when the workspace doesn't exist yet.** `resolve` appends the missing parts as given, so `--workspace out/Run` with ledger or journal under `out/run/` passes the check, then lands in the same directory. The workspace overwrites the ledger. The case trick against an existing directory is caught (realpath canonicalizes case) | `outside_records.rb:43-56`; check before `Workspace.new` at `cli.rb:1489` | `b4_case2.rb`: `check!: accepted` / `ledger now: {"format":2,...,"verdicts":{"forged":1}}` / `same file: true`; `b4_case.rb`: existing dir refused |
| m3 | **A hard link inside the workspace to a record isn't detected.** Workspace writes go in place, through the link, and the journal is appended in place. This needs a pre-existing link (a `cp -al` snapshot, say) | `outside_records.rb:28-35`; `workspace.rb:399` | `b4_misc.rb`: `hard link: check! accepted` / `journal now: {"event":"task_succeeded"}` |
| m4 | **Hashing has side effects.** `binding.eval` and `const_get` on every named constant trigger `autoload` (loading files) and `const_missing`. A `const_missing` that raises a non-`NameError` aborts hashing, and so registration (uncertain item 1) | `content_identity.rb:139-160` | `r_ci.rb e`: `hashing (no call) ran: ["Lazy.const_missing(Thing) ran", "heavy.rb loaded (autoload)"]` / `f. hashing raised RuntimeError: boom` |
| m5 | **A monkey patch on a class the code doesn't name as a constant is invisible.** For example, `String#upcase` changed from app code. This isn't among the listed "can't see" gaps. Patches on *named* library modules (prepend, reopen, `define_method`) were all caught | `content_identity.rb:96-100` | `r_ci.rb c`: `92cf058ad055 -> 92cf058ad055 (call now pwned)`; `a`/`b`/`b2` hashes changed |
| m6 | **Plan timing is strict only to the millisecond, and trusts the journal's clock.** A plan recorded in the same ms as the first trial passes. Clock skew between the trial host and the ledger host lets a later plan through. No real exploit without a forged journal (see X6c) (uncertain item 2) | `composition_ledger.rb:424-428` | `r_time.rb`: `same ms: valid=true []` / `journal clock ahead of ledger clock: valid=true` |
| m7 | **Expiry is required but unbounded.** `9999-12-31` is accepted | `composition_ledger.rb:391` | `r_expiry.rb`: `expires 9999: valid=true, promotes in 3000? true` |

## What held

- **B2:** a later valid reject revokes an older promote. Even with two verdicts in the same millisecond (stubbed clock), the reject won 200/200 (`r_tie.rb`).
- **B1 shape checks:** no trials, unknown trials, unjudged trials, another slot or composition, a missing judge or model identity, a caller's `decided_at` and `uses` are all refused or invalidated, as their specs say.
- **M7:** a plan must be stored, its hash must match its content, and its `created_at` must equal the stored one. `recorded_at` is the ledger's clock, so backdating `created_at` doesn't help.
- **B4:**
  - symlinked records, a dangling symlink, `..` and relative paths, and case variants of an *existing* workspace are all refused (`b4_case.rb`);
  - `Workspace` already refuses symlinks that escape it;
  - the trial runner gives its agents no workspace, so `--out` isn't reachable by an agent;
  - library use is documented as the caller's job (`README.md:794-797`).
- **ContentIdentity:** monkey patches into named library modules are caught: prepend to a singleton class, reopen, `define_method` (`r_ci.rb a/b/b2`). User code that *reopens* a gem module makes the module readable, because `library?` requires every method file to be a library file.
- **M6:** outcome, composition, task and cost changes on a refold are refused and kept in `conflicts`. Id reuse within one journal is reported as damage (code read; not re-attacked beyond X6).
- **Registry:** registering against a standard capability on an empty registry held under threads (2000/2000).
- **Phase 2 caveat:** the ledger and `OutsideRecords` docs don't claim the in-process runtime journal is protected (`composition_ledger.rb:41-44`), so that gap isn't reported.

## Not attacked deeply

- M9's id parity between the runner and the runtime, beyond host (X3); the regression specs cover the provider-named case.
- Journal damage ids (`"<id>@<line>"`) and how they interact with refolds of edited journals. This is Phase 2 territory.
