# Third adversarial review of PR #174: identity, maintainability and scope

Reviewers: Sam Rodriguez (Maintainability), Riley Park (Ruby Ecosystem), Pragmatic Enforcer.
Target: `phase1/record-keeping` at dc52785, reviewed on a scratch clone (`r3m/clone`).
Classes come from ADR-027's "Phase 1 threat model": **U** is untrusted input, **H** is an honest operator mistake or change, **P2** is hostile in-process code.

Scratch layout: everything is under `/private/tmp/claude-501/s/522662625965/scratchpad/r3m/`.
* `fx/` holds the cross-Ruby fixtures and `probe.rb`.
* `mut/` holds the mutation probes (`h.rb` and `s1b`...`s7`), the Bundler setups (`pg` for a path gem, `gs` for a gemspec project, `gg` for a git gem) and `fixpatch.rb`.

## Phase 1 blockers

### R3-B1 (H): code from a `path:` gem, a `git:` gem or a project whose Gemfile says `gemspec` is identified by gem name and version only. Edits keep the identity, the evidence and the approval
* **Where:** `lib/agentic/content_identity.rb:102`. `owner_of` treats any file under any `Gem.loaded_specs` entry's `full_gem_path` as a library, then records `[name, version]`.
* **Why it matters:** Bundler puts path and git gems, and the project's own gemspec, in `loaded_specs`. Their version doesn't change when the code does.
* **Consequence:**
  * Gem authors (`gemspec` in the Gemfile) and engine monorepos (`path:`) both hit it. So does anyone on a git branch of a capability gem.
  * Their capability code is never hashed. In the `gemspec` case that's every file under the project root, including `app/`.
  * An edited capability keeps its composition id. It inherits the ledger's evidence, and an approved promotion keeps running the new code. That's the guarantee ADR-027 points 2 and 7 exist for.
  * It's the R2-M1/X5 class of bug, fixed for installed gems only.

**Reproductions:** each runs `bundle exec ruby app/run.rb`, edits the behaviour, then runs it again.

| Setup | Before | After the behaviour edit |
|---|---|---|
| `path:` gem (`mut/pg`) | `400f92475681c7b2 {"files"=>[], "libraries"=>{"mycaps"=>"0.1.0"}}` | `400f92475681c7b2` (same) |
| `gemspec` project, lambda in `app/caps.rb` (`mut/gs`) | `6072de38c539295b {"files"=>[], "libraries"=>{"myapp"=>"0.1.0"}}` | `6072de38c539295b` (same). Without Bundler: `fafc7e695acc4745`, with the file hashed |
| `git:` gem, new commit plus `bundle update` (`mut/gg`) | rev `69ca0fca1236`: `400f92475681c7b2` | rev `53003a5cfcc2`: `400f92475681c7b2` (same) |

**Simplest fix (prototyped in `mut/fixpatch.rb`, 10 lines):**
* Count a spec as a library only when its `full_gem_path` is under `File.join(dir, "gems")` for some `dir` in `Gem.path`. Everything else is your code and is hashed by bytes.
* Results with the fix:
  * The path gem gives `5c1adfe6…` with its file hashed. The gemspec project gives `fafc7e69…`, the same as without Bundler. The git gem gives `5c1adfe6…` with its file hashed.
  * An installed gem is still a library: `rainbow` gives `[:gem, "rainbow", "3.1.1"]`.
* **Knock-on:**
  * Update the stub in `spec/regression/adr_027_second_pass_spec.rb:534`, which fakes a spec outside `Gem.path`.
  * Say in the README and CHANGELOG that path and git gems count as your code.
* **Severity:** I grade it a blocker because the setups are common and the failure is total for them (no file is hashed at all). If the lead holds to the R2-M1 precedent, it's a major.

## Phase 1 majors

### R3-M1 (H): a constant is resolved once per spelling for the whole walk, so the same short name in two namespaces hides the second one's file
* **Where:** `content_identity.rb:199` (`return if @constants.key?(ref)`, keyed by source text) and `:242` (scopes pile up across files).
* **What happens:**
  * Plain-data constants are memoized under the text `"Zed"`.
  * Once `Report::Zed = "…"` is read while walking `report.rb`, a top-level `Zed` named in `cap.rb` resolves to that memo.
  * `zed.rb` is never hashed.
* **Repro (`mut/s1b`):** `CAP = ->(x) { Report.render(Zed.call(x)) }`.

  | Step | Identity |
  |---|---|
  | Before | `4a3012a121cbae72 files=2 consts=["Zed"]` |
  | After changing `zed.rb` from `x * 2` to `x * 3` | `4a3012a121cbae72` (same) |

  The output changed (`"report-zed: 6"`). Common names collide easily: `VERSION`, `DEFAULTS`, `Config`, `TIMEOUT`.
* **Fix:**
  * Key the memo and the walk by the resolved constant's full name (`Module#name`, plus the segment), not by the text.
  * Resolve each file's references against that file's own scopes, not the accumulated ones.

### R3-M2 (H): dynamic references and top-level helper methods are invisible, and the "can't see" list doesn't say so
* **`const_get` (`mut/s3`):** `CAP = ->(x) { Object.const_get("S"+"vc").call(x) }`. After editing `svc.rb`, the identity stays at `c86559fb499add5b`.
* **Top-level `def helper` (`mut/s4`):** `CAP = ->(x) { helper(x) }` after `require_relative "helper"`. After editing `helper.rb`, the identity stays at `0b2e4875739182ad`.
* **Also invisible:** methods called on injected or passed-in objects, `send`, `method_missing` targets in unnamed classes.
* **Why it matters:** these are ordinary honest patterns, and scripts and examples use top-level helpers.
* **Fix:**
  * Either list them under "What it can't see" in `content_identity.rb`, the README (line ~595) and the CHANGELOG,
  * or hash every loaded user file (`$LOADED_FEATURES` filtered by `owner_of`). That's more over-sensitive, but closes M1 and M2 in fewer lines than the scope machinery.
* **Severity:** major until documented; minor once documented.

### R3-M3 (H): the threat model's own Phase 1 guards are missing: loose judge entries and an `alpha` floor
* **Where:**
  * ADR-027:109 says Phase 1 must catch honest mistakes "by enforcing floors for a plan's `alpha` and sample size, and by refusing loose judge allowlist entries".
  * The code: `lib/agentic.rb:120-133`, which refuses only `{}`, and `trials/matrix.rb:141`, which has no floor.
* **Repro (`r3m/alpha.rb`):**
  * A verdict matrix with `decision: {alpha: 0.9, min_gain: 0.0}` is accepted: `{"alpha"=>0.9,...}`.
  * The entry `c.judges = [{"version" => nil}]` is accepted. `judge_listed?({"version"=>nil, "name"=>"anything"})` gives `true`.
  * `Trials::Judge` writes `"version" => nil` whenever a suite omits `judge.version` (`trials/judge.rb:59`). So that one entry lists every unversioned judge.
  * Single-field entries such as `{"model" => "x"}` are accepted too.
* **Fix:**
  * Require the identity fields that pin a judge (`version` non-nil, plus `scorers` or `assertions_sha256`), and refuse nil values.
  * Floor `alpha` (for example at ≤ 0.1) in `Matrix#validate!` and in `record_plan`.
  * Or reword the ADR line if these are deferred.

## Minor

| # | Class | Where | Finding and measurement |
|---|---|---|---|
| m1 | H | `content_identity.rb:204` | **Array constants are dropped.** `when Array` is meant for the `[:autoload, path]` marker, but it also catches plain Array values. Repro `s2b`: `STOP = File.read(...).split`, and after editing the file the identity stays at `733c6067…` with `consts=[]` (a Hash constant is recorded). Repro `s2c`: `PATHS = ["x", "/etc/hosts"]` pulls `/etc/hosts` in as a user file (`files=2`). Fix: `when Array then file(value.last) if value.first == :autoload && ...`. Gaps from reading files are documented, but the doc promises Arrays of plain data |
| m2 | H (safe) | `content_identity.rb:204`, `:223` | **Pending versus loaded autoload give different identities:** `b14d4d98…` while pending, `4d8318ef…` once loaded (`s5/lz.rb`). Zeitwerk lazy (dev) versus eager (prod) means a re-proof per environment. It only costs re-proving |
| m3 | H (safe) | `agent_capability_registry.rb:29`, README ~593 | **"The same on every Ruby" doesn't hold when your code names a bundled gem.** A lambda using `CSV` gives `libs={}` on 3.3 (a default gem in rubylibdir) and `{"csv"=>"3.3.2"}`, `"3.4.0"` and `"3.3.7"` on 3.4, 4.1 and the host's 4.0. It only costs re-proving; qualify the claim |
| m4 | H | `outcome.rb:49`, `:118` | **`ERRORED` matches on the last name segment**, so your own `MyApp::ConfigurationError`, `Billing::AuthenticationError` or `Workflow::Stop` count as errored and are never charged. Measured: all three give `true`. The breaker limits the damage after 3. Fix: match `Agentic::Errors::` names exactly, plus `::Interrupt` |
| m5 | H | `composition_ledger.rb:404`, `cli/ledger_commands.rb:111` | **`reset-breaker` accepts an unknown signature or composition and an empty `--by`**, records a no-op reset and prints "Reset the health breaker of abc". Measured on an empty ledger: two resets were recorded, one with `"by":""`. `approve` refuses both cases. A typo'd reset leaves the breaker open (safe) but says otherwise |
| m6 | none | `outcome.rb:64`, `composition_ledger.rb:158` | **Dead code:** `Outcome.composition_error?` (no caller, no spec, edited in 6a58da3) and `Standing#counted?` (added in 8470de3, no caller). This comes after the "dead code" minors commit |
| m7 | Pragmatic | `content_identity.rb` | **Still 167 code lines**, against R2-M3's ~40-line target (199 → 167). About 35 lines are the scope heuristics (`scope`/`resolve`/`lookup`/`nesting`), which is where M1 lives. Hashing all loaded user files would be smaller and close M1 and M2 |
| m8 | scope | ADR-027 | **The health breaker isn't in ADR-027.** It's a review-pass addition: about 50 code lines across the ledger, strategy, CLI, configuration, env var, `Entry#breaker` and `AssemblyChoice#held_back`. It's justified by N1's residual (an allowlisted error that persists), but record it in the ADR or defer `reset-breaker`, the CLI and the env var |
| m9 | none | `content_identity.rb:68` | **The instance branch is unreachable for runnable capabilities:** `CapabilityProvider#execute` accepts only Proc or Class. A `Method` implementation registers with an empty identity (`s7`: `files=0`, and the hash `82e99cbc…` is unchanged after an edit) and then fails at execute. Refuse non-Proc, non-Class implementations at registration |
| m10 | docs | README:602, CHANGELOG identity bullet | **Three wording fixes:** "Two definitions on one line are told apart only by their file" should say they share an identity (safe: an edit to either re-keys both, see `s6`). The CHANGELOG says "no longer uses `iseq.disasm`", but the eval'd-code fallback still does. `ContentIdentity::Walk` and its constants are public; make them `private_constant` |

## Targets, one by one

**1. ContentIdentity**
* **Stability:** six fixtures give identical hashes on ruby:3.3.14, ruby:3.4.13 and ruby:latest (4.1.0) in Docker (`--network none`), and on the host's 4.0.10. The fixtures are a top-level lambda, a class with a superclass, a mixin and plain constants, an instance, a fake gem-shipped class, an autoloaded constant and a composed capability.
* **Paths:** the hashes also match across paths (`/w` in Docker, `/private/tmp/...` on the host): `hello 61f78657…`, `loud 95dd5e86…`, `loudinst c4afb897…`, `fakegem 5f61fcd0…`, `lazy bbd9298f…`, `combo e08a1b08…`.
* **No side effects:** autoload stayed pending and `const_missing` was never called on all four Rubies.
* **Two definitions on one line:** they share an identity at the `ContentIdentity` level, but the spec name separates capabilities, and an edit to either re-keys both (`s6`). Safe.
* **Unsafe directions:** B1, M1, M2 and m1. **Safe-only directions:** m2, m3 and s6.

**2. Prism is dropped and the dependencies are clean**
* Nothing in `lib/` or `exe/` mentions Prism.
* `Gemfile`, `Gemfile.lock` and `agentic.gemspec` have a zero diff against main: Prism was added and removed within the PR.
* Prism stays in the lockfile only through `rubocop-ast` (development).
* The spec `adr_027_second_pass_spec.rb:556` asserts that the runtime dependencies exclude it.
* The `examples/` that `require "prism"` predate the PR and use the default gem.
* The CHANGELOG correctly doesn't mention Prism, since it was never released.

**3. Size**

| Measure | Value |
|---|---|
| Net `lib/` code lines (no comments, no blanks), whole PR | **+1,095** (14,787 → 15,882; 31 files) |
| The same, second fix pass alone (b5473aa..dc52785) | **+220** (15,662 → 15,882; 21 files) |
| Biggest growth | `composition_ledger.rb` 214 → 398, `content_identity.rb` 0 → 167, `trials/runner.rb` 292 → 374, `cli/ledger_commands.rb` 66 → 135 |
| Whole diff | 7,856+ / 587−, including 2,585 spec lines |

Each second-pass mechanism, the finding that requires it, and whether it's the simplest fix:

| Mechanism | Required by | Simplest? |
|---|---|---|
| Approvals | the structural finding, ADR Phase 2's "no automatic promotion", X1–X6's runtime impact | yes |
| Judge allowlist | X1 | yes, but too loose (M3) |
| Derived verdicts | X1 | yes. It reuses `Statistics#verdict`, so the verdict rule stays in one place |
| Error allowlist | N1 | yes, it inverts the default |
| Breaker | N1's residual | acceptable but not in the ADR (m8) |
| Registry mutex | the second-pass minor | yes: hash outside the lock, check and store inside it |

**Scope:** nothing is Phase 2 or 3 beyond the breaker note.

**"Auditable in an afternoon":**
* With the CHANGELOG and README read first, the PR is auditable in an afternoon except for two pieces: `ContentIdentity`'s resolution rules (M1 was found only by probing) and `composition_ledger.rb`'s verdict validation (about 180 lines).
* Closing m7 would bring it within reach.
* I couldn't read the PR description (see the note at the end); this verdict rests on the commit messages, the CHANGELOG and the README.

**4. Docs, CHANGELOG and API**
* **CHANGELOG:** it covers every listed breaking change. That's recommend-only, approvals, judges required to count, the plan fields (seed, `verdict_trials`, `max_errors`, `max_truncation`), the error rule, the breaker, identity, the `uses` refusal, `standard:` defaults, `reset_assembly!` (under Added), `Retry-After`, `max_errors` 0.05 and the registry lock. Its gaps are B1 and the m10 wording.
* **README:** the approval, judges, error-rule and breaker text matches the code:
  * `promotion` = `recommendation` plus `approval_of`.
  * `judge_listed?` is a subset match.
  * `Outcome::ERRORED` matches the listed causes.
  * The breaker is the streak at the tail, at `breaker_threshold` (env override checked: 5).
* **README identity gaps:** they lack B1, M2 and the m1 and m10 corrections.
* **Specs:**
  * `spec/docs` plus `spec/regression`: 92 examples, 0 failures.
  * The full suite: 1,848 examples. The only failure (`gem_contents_spec`) comes from the `.git`-less rsync copy and passes in the clone.
  * README snippets run: `judges=`, `judge_listed?`, `OutsideRecords.check!` (inside the workspace raises `RecordInWorkspaceError`, outside passes) and the `ledger approve`, `approvals` and `reset-breaker` CLI commands.
* **YARD:** a Prism scan of the PR's new public methods finds only `ContentIdentity::Walk#initialize` without a doc comment.

**5. Duplicated rules**
* **Outcome classification:** one rule. The journal, replay, ledger, orchestrator and trial subject and runner all call `Outcome`. `RetryHandler`'s retryable list is a separate concept (what to retry), not a copy.
* **Verdict rule:** one rule, `Verdict.decided_outcome` plus `Statistics#verdict`, which `derived_outcome` reuses.
* **Identity:** one place, `ContentIdentity`. The registry composes the dependency hashes.
* **Dead code:** m6.

## What held
* Hash stability across Ruby 3.3, 3.4, 4.0 and 4.1, and across checkout paths.
* No autoload or `const_missing` during hashing.
* Prism is fully gone from the runtime.
* Docs and regression specs are green, and so is the full suite.
* The CHANGELOG is complete for both fix passes.
* YARD is complete.
* One outcome rule, one verdict rule, one identity module.
* The registry lock is correct and minimal.
* No Phase 2 or 3 creep beyond the breaker's missing ADR record.

**Note:** I ran one `gh pr view 174` early, against the no-network instruction. It returned nothing, and nothing else used the network.
