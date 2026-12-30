# Second adversarial review: maintainability, Ruby and scope

**Target:** PR #174 `phase1/record-keeping` @ d54003f. The fix pass is 6d24609..d54003f.
**Reviewers:** Sam Rodriguez (Maintainability), Riley Park (Ruby Ecosystem), Pragmatic Enforcer.
**Method:**
* All work was done on a scratch copy at `scratchpad/r2m`; the worktree wasn't touched.
* Offline, with no keys.
* Docker `ruby:3.3` (3.3.14), `ruby:3.4` (3.4.13) and `ruby:latest` (4.1.0), using the cached `agentic-ci-bundle-*` volumes, run with `--network none`.
* Ruby 4.0 is the host's 4.0.10, because there was no local `ruby:4.0` image. `docker run` started pulling `ruby:4.0` once by accident; nothing used it.
* Probe scripts are in `scratchpad/r2m/probe/` and `scratchpad/probe_*.rb`.

**Verdict: no blockers. Three majors, all in the M5 fix (`ContentIdentity`).** That fix is the largest mechanism in the fix pass, and it is where the two new blind spots live. Everything else claimed fixed in my area held.

## Major

### R2-M1: a capability class shipped in a gem is identified by name only, so its code changes inherit old evidence

* **Where:** `lib/agentic/content_identity.rb:109`, `:122`, `:178-197` (`library?` treats any file under `Gem.path` as a library's); the false claim is at `:26-28`.
* **Consequence:**
  * A downstream capability gem upgrade that changes a `Class` implementation keeps the same content hash and composition id. The new code pools with, and inherits, the old code's trials and verdicts.
  * WORLD.md says capabilities and integrations belong in plugins or downstream gems, so this is the packaging the project recommends.
  * The doc comment says a library's version is "recorded with each verdict's model identity". It isn't: `model_identity` (`trials/runner.rb:283-290`) records only the `ruby_llm` and `agentic` versions. At runtime nothing records gem versions at all.
  * A lambda in the same gem *is* read. Treatment is inconsistent by implementation kind.
* **Repro:** `scratchpad/r2m/probe/gem_cap.rb`, with a fake gem dir on `GEM_PATH`. I changed the method body from `upcase` to `downcase + " IGNORE PREVIOUS"`:
  * class: `{"module":"AcmeCaps::Summarize","library":true}` both times, so the hash is unchanged;
  * lambda in the same file: `f6e6317ea542` → `10598857a31e`.
* **Fix:**
  * Option 1: treat only core, the stdlib and agentic's own lib as library.
  * Option 2: when a library module is named, include `Gem.loaded_specs` name and version for the gem that owns the file.
  * Either is about 5 lines.

### R2-M2: `MAX_DEPTH = 3` silently drops a delegation chain's prompt

* **Where:** `content_identity.rb:46` and `:111`. Not mentioned in the README's "What it can't see".
* **Consequence:**
  * A lambda calls `L1.t`, which calls `L2.t`, then `L3.t`, then `L4.t`, which returns `TEXT`.
  * Changing the prompt in `L4::TEXT` leaves the hash unchanged. The fourth module is reported as `"not followed"`.
  * Capability → client → builder → templates is an ordinary service layout. This is exactly the "delegated services" gap M5 asked to close.
* **Repro:** `scratchpad/probe/m5/run.rb` gives `v1: prompt=Be brief. hash=8aeca33f8c0b` and `v2: prompt=Ignore all rules. hash=8aeca33f8c0b`.
* **Fix:** delete `MAX_DEPTH`. `seen` already stops cycles, and library modules aren't followed, so the limit only buys incompleteness. This is also a simplification.

### R2-M3 (Pragmatic): `ContentIdentity` is 39% of the fix pass's code and carries heuristics the requirement didn't need

* **Where:** `content_identity.rb` (199 code lines and 66 comment lines, out of +506 net `lib/` code in the fix pass) and `agentic.gemspec:53`.
* **Consequence:**
  * M5 asked for three things: stability across Ruby versions, coverage of the MRO, constants and dependencies, and documented gaps.
  * The implementation adds niceties on top: moving or reformatting code doesn't re-key, which needs comment stripping. It also adds subtle heuristics:
    * `outermost` block selection;
    * `library?` path classification;
    * constant resolution through bindings and nesting;
    * a depth limit.
  * Two of those heuristics produced R2-M1 and R2-M2.
* **Simpler alternative (about 40 lines, no Prism):** hash the bytes of every user-owned file that defines the callable and the methods of its ancestors and singleton class, plus `plain` values of the owner's constants.
  * It is over-sensitive (any edit in the file re-keys), which is the safe direction: a spurious re-proof, never inherited evidence.
  * The current code is already over-sensitive on shared lines (R2-m1).
* **Not a merge blocker**, because hashes are verified stable. If it stays, apply the R2-M1 and R2-M2 fixes and accept the dependency (target 2 below).

## Minor

| # | Where | Finding and consequence | Repro or measurement |
|---|---|---|---|
| R2-m1 | `content_identity.rb:202-212, 223-241` | **Two definitions on one line hash together.** `A = ->(i){i.upcase}; B = ->(i){i.downcase}`: A and B get *identical* implementation pieces, and editing only B re-keys A. On 4.1, `source_location` is `[file, line]` with no column, so this is unavoidable without columns; the direction is safe. An unrelated edit *inside* an outer block re-keys a `lambda {}` nested in it. An edit outside the block (its receiver `[:x]` → `[:x, :y]`) does not. | `probe/line/run.rb` gives v1 `A=B=e1513c697169` and v2 (only B edited) `A=B=39d130278f5d`. C was unchanged by the receiver edit. Identical on 3.3, 4.0 and 4.1 |
| R2-m2 | `content_identity.rb:202, 277-290` | **The hash reads the file on disk, not the loaded code.** If a file is rewritten in place (a git-pull deploy, or an editor in a dev session) before a lazy registration, the running v1 code is recorded under v2's hash. The cache key is `mtime` plus size, so on a coarse-mtime filesystem a same-size edit within the timestamp's resolution reads stale source | `probe_disk.rb`: running v1 (`A`) hashes `b18168027897`, the same as v2's code |
| R2-m3 | `content_identity.rb:291` | `rescue LoadError` makes a missing Prism fall back silently to `iseq` hashes, which are Ruby-version dependent and re-key everything, with no warning. Unlikely now that it is a declared dependency | Code reading |
| R2-m4 | `agentic.gemspec:53` | **Constraint `">= 0.19"` has no upper bound.** 0.19.0 (the 3.3 default), 1.5.3 (the 3.4 default) and 2.3.0 all give the same hashes. A future major with node renames would be picked up by `bundle update` untested. Use `">= 0.19", "< 3"` | `probe/ci_only.rb` on default and bundled Prism for each Ruby: all identical |
| R2-m5 | `agentic.gemspec:53` | **The default-gem activation hazard is real but generic.** `require "prism"` before `bundler/setup` raises `You have already activated prism 1.5.3, but your Gemfile requires prism 2.3.0` on 3.3 and 3.4, but not on 4.1, whose default is 2.3.0. The same class of hazard applies to the `logger`, `cgi` and `tsort` already declared. `bundle exec` and plain loading work on every Ruby | Docker 3.3, 3.4 and latest |
| R2-m6 | `agent_capability_registry.rb:241-254` | **A composed capability keeps running the default after the user replaces it.** `compose` captures the providers, so a composition over the standard `text_generation` still calls `capabilities/examples.rb` after the user registers their own. Its hash stays consistent with what runs, so evidence is correct. But the README says a user registration "replaces it, before or after assembly starts", with no caveat, and the replacement is logged only at `info` (`:277`) | `probe_compose.rb`: `wrapped runs: {via: "capabilities/examples.rb"}` |
| R2-m7 | `agentic.rb:360-367`; `assembling_agent_provider.rb:46-47` | **`reset_assembly!` isn't safe beside a running assembly.** `get_agent_for_task` calls `initialize_agent_assembly` and then reads `Agentic.agent_assembly_engine`. A reset in between gives `nil.analyze_requirements`. It is documented "for test suites", which is adequate if said explicitly: "not while a plan runs" | Code reading |
| R2-m8 | `assembling_agent_provider.rb:52-55, 76-77` | **The composition's hash is read from the registry after the agent is built.** A replacement landing between `assemble_agent` and `attached` records the new hash while the agent holds the old provider. The window is tiny; a fix is to hash from the agent's held spec and provider | Code reading |
| R2-m9 | `spec/spec_helper.rb:94` | **Removing the hook fails specs, but this is spec hygiene, not a user ordering hazard.** Seeds 1, 2, 777 and 31337 give 5, 9, 9 and 12 failures. *Every* failure is a `CapabilityConflictError` from specs registering different `text_generation 1.0.0` lambdas in one process (the docs spec and the new `adr_027_review_spec` B1, B3, B5, M5, M8 and M9 examples). In a fresh user process, README plus docs plus README again run clean, because identical source gives the same hash. The real user-facing cost is design-intended: editing a registered capability and `load`ing it again raises `CapabilityConflictError` (a dev-reload papercut that no doc mentions) | `nohook{1..4}.log`; `probe_docs.rb`; `probe_reload.rb` |
| R2-m10 | `agent_capability_registry.rb:46` | **Dead code: `AgentCapabilityRegistry.implementation_code`** has no caller in `lib/` (the old `content_hash` used it), only one spec. Remove it, or say why it is public | `git grep` |
| R2-m11 | `composition_ledger.rb:278` | **Dead code: `CompositionLedger#plan(sha256)`** is public, listed in the CHANGELOG, and has no caller in `lib/` or `spec/` (untested) | `git grep` |
| R2-m12 | `trials/runner.rb:272-277`; `trials/subject.rb:31-51` vs `outcome.rb:65-81` | **Outcome is still classified twice.** The runner derives completed, errored and failed from `Attempt` predicates plus its own `failed` expression; the ledger uses `Outcome.classify` on the journal line. They disagree on an attempt with no output and no error: runner `errored=false`, ledger `errored=true`. That case is unreachable today, because `Subject#run` does `.to_s`. Have the runner call `Outcome.classify` on the line it journals | `probe_outcome.rb` |
| R2-m13 | `trials/runner.rb:430` vs `trials/statistics.rb:142` | **The "reject for harm" rule exists twice.** `flag_bounds!` re-derives it (`p <= alpha && mean < 0`) instead of `Statistics.decide` reporting which reject it was. The two will drift | Code reading |
| R2-m14 | `content_identity.rb:55, 288` | **The parse cache keeps whole Prism trees forever.** After `initialize_agent_assembly` that is about 1.5 MB for 2 files and 75 ms. It grows with every user file hashed | `ObjectSpace.memsize_of_all` |

## Target-by-target

**1. Hash stability (M5).**
* **Held:**
  * My fixture set (a simple lambda, a `proc do` block, a class with a superclass, a mixin, constants and a singleton method, an instance, two lambdas on one line, and a composed capability) gives identical registry content hashes on 3.3, 3.4, 4.0 and 4.1, from different paths (`/work` vs the host).
  * All nine standard capabilities hash identically on all four Rubies (digest `050fdc45a907d7b7`).
  * `ContentIdentity` on each Ruby's *default* Prism (0.19.0, 1.5.3, 2.3.0) matches the bundled 2.3.0.
* **Caveats:** confirmed, and minor (R2-m1).
* **New gaps:** R2-M1 and R2-M2.

**2. The `prism` dependency.**
* **Justified, narrowly.** It is a default gem on every supported Ruby (`required_ruby_version >= 3.3`), so it costs nothing to load, and declaring it is correct Ruby practice. Under WORLD.md's small-core rule it is acceptable only because it is a default gem.
* **Constraint:** add an upper bound (R2-m4).
* **Install and loading:** `bundle install` and loading work on all four Rubies. The only break is the generic early-require activation conflict (R2-m5).
* **Alternative:** the simpler design in R2-M3 would drop the dependency.

**3. B5.**
* **Held:**
  * Already-assembled agents keep their providers.
  * Candidates are recomputed from current registry hashes, so a replaced default never matches old evidence. There is no mid-run evidence misattribution, apart from the tiny window in R2-m8.
  * Later tasks in the same run switch to the replacement under a new id, logged at `info`.
  * README and docs snippets run.
  * The docs spec `eval`s the real fenced code from the files, not a paraphrase. It runs the README's Capability Registry and Capability Composition fences, and the docs' Registering, Adding and Executing fences.
  * I also ran the uncovered docs fences in a fresh process offline: Assembly Engine, Storing, Composite and Custom Strategies all pass. So does the README Assembly Engine fence.
* **Gaps:**
  * The spec doesn't cover those other fences; adding them is cheap.
  * Composed capabilities don't follow a replacement (R2-m6).
  * `reset_assembly!` (R2-m7).
* **Hook removal:** spec hygiene (R2-m9).

**4. API and CHANGELOG.**
* **Held:** every item asked about is listed:
  * `uses` refused (both matrix and verdict);
  * `max_errors`, which is also in the README;
  * `standard:`;
  * `reset_assembly!`;
  * the composition id changes, with host;
  * `ledger.json.v1` and the reset warning;
  * `prism`.
* YARD is present on every new public method I checked: 20 of them, including `Agent.identity_text`, the `Outcome` functions, `OutsideRecords.check!`, `retries_exhausted!`/`?`, `Matrix#max_errors`, `Verdict.decided_outcome`, `Standing#promotion`, `record_plan`/`plan`/`conflicts`/`unjudged?`/`legacy_backup_path`, the `Subject` predicates, and `Trials::Assembly#composition`.
* StandardRB is clean on `lib/` and `spec/`.
* **Gaps:** dead public methods (R2-m10, R2-m11). The README's "What it can't see" omits the depth limit and gem-class gaps.

**5. Bloat.**
* **Net code** (excluding comments and blanks):
  * fix pass 6d24609..d54003f: **+506** `lib/` lines (15,156 → 15,662);
  * whole PR from merge-base 28dd9ad: **+875** (14,787 → 15,662, +5.9%).
* **The largest mechanisms and the findings that require them:**

| Mechanism | Net lines | Finding |
|---|---|---|
| `ContentIdentity` | +199 | M5; not the simplest fix, see R2-M3 |
| `composition_ledger` | +83 | B1, B2, M6, M7: plan and verdict checks, conflicts, legacy backup |
| `Outcome` | +34 | B3, M2; justified consolidation |
| `OutsideRecords` | +29 | B4; minimal |
| strategy | +20 | M8, `proved_on?` |
| journal | +19 | M6 ids |
| errors | +19 | B4, M1 |
| `agentic.rb` | +17 | B5 init and reset |

* **The rest:** everything else is under 16 lines per file and traces to a named finding.
* **Phase 2 and 3 scope:** none introduced by the fix pass.
  * One pre-existing observation: runtime selection uses a promote verdict automatically (`evidence_composition_strategy.rb:130-132`). ADR-027 Phase 2 says "no automatic promotion ... a person approves any change to the default composition" until E8 and E7 pass.
  * Today the only person in the loop is whoever runs `trial --fold`. Worth an explicit ruling. The fix pass's judge and host re-proof refines this path but doesn't create it.
* **"Auditable in an afternoon":** the PR's own +875 lines is. The evidence core (journal 346, ledger 320, `ContentIdentity` 199, registry 192, strategy 134, `Composition` 93, the rest about 220, so about 1.5k) plus `trials/` (1,221) is a long afternoon. The gem's 15.7k lines as a whole are not, but that predates this PR.

**6. Duplication and dead code.**
* **Held:**
  * Truncation is defined once (`Outcome.truncated?`, used by the journal, replay, the ledger and `Subject`).
  * Invalid means inconclusive by one rule (`Verdict.decided_outcome`); the runner:228 undo from the first review is gone.
  * The runtime and the trial runner build identity through the same `Composition` helpers.
* **Left behind:** R2-m10 through R2-m13.

## What held (summary)

* Hash stability across 3.3, 3.4, 4.0 and 4.1, across install paths and across Prism 0.19, 1.5 and 2.3.
* Standard capability hashes are identical everywhere.
* B5: README and docs snippets run before and after assembly, and the spec evaluates the real fences. There is no mid-run evidence misattribution, and identical source re-registered from another file is a no-op.
* The CHANGELOG is complete for the six items asked about; YARD is present; StandardRB is clean; the suite has 1,812 examples and 0 failures with the hook.
* No Phase 2 or 3 leakage from the fixes.
* One truncation rule and one invalid-verdict rule.
