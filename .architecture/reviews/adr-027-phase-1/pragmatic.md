# PR #174 (ADR-027 Phase 1): Pragmatic Enforcer review

Worktree: `/Users/valentino/src/agentic/.claude/worktrees/agent-ad0fef52132eb2902`, `origin/main...HEAD` (8 commits).

## Size

- `lib/`: +1071 / -306, net **+765**. Of that, code is net **+369** (560 added, 191 removed); comments and blank lines are net +396 (YARD and ADR cross-references).
- New files: `verdict.rb` (130 lines), `analysis_plan.rb` (98 lines). The rest is edits to 20 existing files.
- About 370 lines of code for ten ADR points, a ledger rewrite (stored increments become computed totals) and a journal attempt model is not bloat. The ADR's "as small as the requirements allow" is mostly met. The findings below would save about 60 to 90 lines of code.
- No Phase 2 or Phase 3 code was found. No grants, no seeds, no runtime enforcement of the outside items, no per-part verdicts, no lineage or niche views. Each place that touches an outside item has a comment that defers enforcement to Phase 2 (`composition_ledger.rb:36-39`, `execution_journal.rb:27-29`). That matches point 10.

## Findings

### M1 (major, duplicated mechanism): "invalid means inconclusive" is done twice and undone in between

- `trials/runner.rb:419-426`: `inconclusive_if_invalid!` sets `outcome = "inconclusive"` and saves the old outcome as `test_outcome` in the summary's verdict hash.
- `trials/runner.rb:228`: `verdict_record` then passes `decided["test_outcome"] || decided["outcome"]` to `Verdict.new`, which undoes that flip.
- `verdict.rb:82-86`: `Verdict#initialize` does the same flip again, also into `statistics["test_outcome"]`.

So one rule lives in two places, with a step between them that undoes the first. If either copy changes, they drift apart.

- **Simplification:** keep the rule only in `Verdict`. In `section`, build the summary's verdict hash from the `Verdict`'s outcome, or call `Verdict.new` once and merge `outcome`, `valid` and `statistics["test_outcome"]` back into the summary. Then delete `inconclusive_if_invalid!` and the `|| decided["outcome"]` workaround.
- **Counter-case:** regression case 9 (`e8_stage_a_spec.rb:163-173`) checks both `summary["sections"]["all"]["verdict"]["outcome"] == "inconclusive"` and `result.verdict.outcome == "inconclusive"`. Both still hold if the summary takes its value from the `Verdict`. Nothing is lost.
- **Saves:** about 10 lines, and one source of truth.

### M2 (minor to major, one-user abstraction): `AnalysisPlan` is a 98-line class with one caller

- Point 8 asks that the plan be "written and hashed before any evidence", that a verdict point to it, and that a verdict whose plan postdates its first trial be invalid.
- In lib, the only thing that builds a plan is the runner (`runner.rb:205-215`, `:177`). The only part anything reads is `plan.reference` (`{"sha256", "created_at"}`). The ledger checks only `created_at` (`composition_ledger.rb:230-233`) and never the hash.
- `AnalysisPlan.read` and `.from_h` (`analysis_plan.rb:31-49`, about 17 lines) are used only by `runner_spec.rb:253`. That is tamper-checking with no production caller.
- WORLD.md says "two concrete uses before one abstraction". The plan has one.
- **Simplification, smallest step:** delete `read` and `from_h`. In the spec, compare the hash by recomputing it inline. Saves about 17 lines.
- **Simplification, full collapse:** write `plan.json` from a Hash in the runner, with `sha256` over canonical JSON, in about 15 lines. Return `{"sha256", "created_at"}` as the reference. `spec/support/ledger_helpers.rb:33` then passes a literal reference. Saves about 70 lines, comments included.
- **Counter-case:** E8 stage B drives its cases "through the real assembly, journal and runner", so the runner is still the only writer. A named type does document the sixth record next to `Verdict`. That is a fair reason to keep the class, but not the unused `read` and `from_h`.
- **Recommendation:** at least the smallest step.

### m1 (minor, duplicated helper): canonical JSON exists twice, JSON round-tripping in about five places

- `analysis_plan.rb:90-96` and `composition.rb:168-176` hold the same `canonical` sort-keys method. The Composition copy also turns Symbols into Strings.
- `JSON.parse(JSON.generate(h))` appears as a lambda in `verdict.rb:79` and `analysis_plan.rb:58`, and inline in `composition_ledger.rb:206,356` and `agent_capability_registry.rb:35`.
- This is two concrete uses, so one shared helper (say `Composition.canonical`, or a small module function) is allowed under WORLD.md's rule.
- **Saves:** about 8 lines.
- If M2's full collapse is done, the AnalysisPlan copy disappears anyway.

### m2 (minor, field that carries no information): `mount` on capability parts is a constant

- `composition.rb:82`: `capability_part(..., mount: "capability")` is never called with a `mount:` argument. Its two callers are `evidence_composition_strategy.rb:145` and `trials/assembly.rb:99`.
- `composition.rb:107` defaults it to `"capability"` again.
- Every capability's mount is therefore `"capability"`, so it adds nothing to identity. Point 2's "where each part is placed" is met by `mount` on non-capability `parts` (fragments and blocks), which do vary.
- **Simplification:** drop the `mount:` keyword and the `mount` key on capabilities. Keep it on `parts`.
- **Counter-case:** someday a capability could be mounted somewhere other than as a tool. That is Phase 3 placement work and can add the field when it happens. Composition ids already change in this PR, so there is no compatibility cost now.
- **Saves:** about 4 lines, plus noise in every ledger record.

### m3 (minor, single-use helpers and unused defaults)

- `composition.rb:141-143`: `with_capabilities` has one caller, `with_capability_version`. Inline it. Saves about 5 lines.
- `execution_journal.rb:147-150`: `Attempt#event` is read only by `execution_journal_evidence_spec.rb:149`. Use `a.outcome[:event]` there. Saves 4 lines.
- `evidence_composition_strategy.rb:132` (`registry = AgentCapabilityRegistry.instance`) and `trials/assembly.rb:96` (`registry = AgentCapabilityRegistry.instance`): the lib caller always passes a registry. The defaults exist only for one spec call (`evidence_composition_strategy_spec.rb:180`) and the runner's no-argument `Assembly#composition`. Keeping them is harmless. Drop them only if you want the dependency explicit. Saves 0 lines; listed for completeness.

### m4 (minor, copied but never read): the ledger trial record copies journal-only fields

`composition_ledger.rb:361-364` copies these into every trial record:

- `llm_attempts`: no spec or lib code reads it from the ledger. The journal assertions are at `execution_journal_evidence_spec.rb:163` and `assembly_loop_spec.rb:130`. Point 6 says each attempt is *journaled*. The journal line already holds it.
- `parts_mismatch` and `requested_composition_id`: every spec reads them from `to_journal`, never from the ledger. Point 9 says to "stop or flag the run", and the `agent_built` line is that flag.

Leaving them out of the ledger saves 2 lines and stops the ledger file from growing with a copy of every attempt array.

- **Counter-case:** E8 stage B checks "every required field and total right". If its outside author expects these in the ledger, they would have to be added back. Point 3 says the ledger is computed from journals, and `"journal" => state.path` is already kept for audit. Keep `journal`, and drop the other two copies unless #170's field list names them.

### m5 (minor, option with only a test user): matrix `ceiling` and `floor` are configurable

- `trials/matrix.rb:160-168`: the only place that sets them is `runner_spec.rb:167` (`"ceiling" => 1.0, "floor" => 0.0`), so a stubbed model that passes everything can still yield a valid verdict.
- #168 asks for a ceiling and floor check, not tunable ones.
- **Simplification:** use constants (`CEILING = 0.9`, `FLOOR = 0.1`). Rewrite that spec so the stub passes about half the time, or stub `Matrix#ceiling`.
- **Counter-case:** suites with a different base rate may genuinely need another threshold. That is not shown yet, and a declared threshold is itself a rule of proof, which is an outside item.
- **Saves:** about 6 lines. Low priority.

## Checked and justified (keep)

- **`Verdict` as its own record** (`verdict.rb`). Point 4 lists its fields word for word. `invalidate` is used by `record_verdict` (point 8). `expired?`, `status` and `promotes?` implement "expired means unknown". `from_h` is used by `lookup`. This is not a duplicate of the runner's verdict hash: the hash holds test statistics, and `Verdict` is the stored judgement. The overlap is only the outcome rule (M1).
- **Content hashing through iseq disassembly** (`agent_capability_registry.rb:24-60`). Point 2 asks for "spec and implementation source", and point 7 asks to refuse reuse. Hashing the file's content would refuse a re-register whenever an unrelated line in the file changes, and `source_location` alone misses edits made in place. Regression case 1 depends on it. It is the simplest correct option.
- **`@hashes` and `CapabilityConflictError`.** Required by point 7.
- **`spec_helper` clearing the registry.** Forced by point 7, because the singleton would otherwise reject a re-registration between specs. That is correct test isolation, not machinery.
- **`Composition#parts`** (non-capability parts, with `kind`, `id`, `sha256` and `mount`), **`instructions` and `settings`.** Point 2. Regression case 11 needs `instructions`.
- **`AssemblyChoice#requested`, `#attached` and `#mismatch?`, plus the provider's `attached`.** Point 9, first bullet, and regression case 2.
- **Journal stable ids, the `line-<sha>` fallback for old lines, dedupe on replay, and the `Attempt` model.** Point 9, second bullet, and point 7, second bullet. Regression cases 3 and 10. Without an id, an old line has nothing to key a trial on. The non-object-line damage branch is needed, because `parsed[:id] ||=` assumes a Hash.
- **Ledger totals computed from trial records, `KEPT_NIL`, and evaluation and journal verdict sources.** Points 1 and 3, and regression cases 4 and 5.
- **`forgotten` tombstones.** They keep a behavior that already existed: under format 1, `folded_plans` stopped a forgotten plan from being refolded. Keying by trial id without tombstones would let `ledger fold` bring forgotten evidence back.
- **Reading a format 1 ledger as legacy.** WORLD.md says people's agents run on this, and `fold` runs at every `plan_completed`. Raising on an old `ledger.json` would break `agentic execute` for existing users. About 10 lines is cheap.
- **One retry layer** (`config.max_retries = 0`, `LlmClient#attempt`, `note_attempt`, `last_attempts`, and the journal's `attempt_fields` with its `@agents` map). Point 6. The new `LlmRefusalError` rescue is needed because attempts now always raise. `RetryHandler#safe` is needed because the sanitized logging moved out of `LlmClient` into the one layer that is left.
- **Run-id prefixes and `Result#run_id` and `#verdict`.** Point 9, third bullet, and regression case 13.
- **Ceiling and floor flag, and the zero-width interval rule** (`statistics.rb:136`). Point 9, fourth bullet, and #168. Each has its own regression spec (case 9, both examples). They overlap, since a ceiling makes the verdict invalid anyway, but a zero-width interval can happen away from the bounds. Note that the zero-width rule changes a rule of proof, which is an outside item. It is in the ADR's scope only through point 9 and #168, so it should be called out in the PR description.
- **`PLANNING_SD`, `difference_sd_declared?` and the "no pilot" label.** Point 5 ("the number of tasks comes from a pilot"). About 6 lines that make the no-pilot case visible instead of silent.
- **Outside-item comments** in Judge, Statistics, the ledger, the journal and the runner. Point 10, first bullet.
- **The kill criterion.** Promotion is exactly "a valid, unexpired verdict says promote" (`Standing#promotion`, `composition_ledger.rb:107-109`), and the verdict points to the plan's content hash. No extra gating machinery (thresholds, tallies or multi-verdict quorum) was added, so there is nothing for the kill criterion to remove.

## Estimated savings

| Finding | Lines saved |
|---|---|
| M1 | about 10 |
| M2 | about 17 (smallest step) to about 70 (full collapse) |
| m1 | about 8 |
| m2 | about 4 |
| m3 | about 9 |
| m4 | about 2 |
| m5 | about 6 |
| **Total** | **about 55 to 110** |

That is roughly 15 to 30% of the net code added.
