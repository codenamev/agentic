# Experiment 002: E2 Haiku arm, with an output budget that can't truncate (#155)

**Status:** run 2026-12-24. Valid (no truncation), but at the ceiling: Haiku's figures can't be measured on this suite. Pre-registered 2026-12-24. Everything in "Fixed before running" is decided before any data exists.

**Why:** in experiment 001, 71 of Claude Haiku 5.5's 150 runs were cut off at `max_tokens` 800 by hidden reasoning, and every answer that wasn't cut off passed. So 001's Haiku figures measured truncation, not run-to-run noise or the candidate change, and they weren't used to size anything. This experiment re-runs that arm with the cap removed as a factor.

## Fixed before running

**Identical to 001's Haiku arm** (`e2/matrix-openrouter.yml`):
- the same 25 tasks and 144 hidden test cases (`e2/tasks.rb`; `self_check.rb` must pass before the run);
- the same containerized scorer;
- the same two versions (current, and candidate with the `edge-cases` v1 instruction);
- the same model (`anthropic/claude-haiku-5.5` via OpenRouter), default temperature, and seed `20261223`;
- 25 tasks × 3 runs × 2 versions = 150 runs, interleaved.

**The only change** (`e2/matrix-openrouter-002.yml`): `max_tokens` goes from 800 to 8,000.

**Validity condition:** `max_truncation: 0`. If any run is cut off by the output limit (the runner records it as `truncated` since #167), the verdict is marked invalid, and the experiment's figures aren't used to size anything. It would need a larger budget or a reasoning-effort control, as a new experiment.

**Budget:** a cap of $2.00, enforced by the runner. Expected about $0.10–0.20, since answers may now use several thousand tokens of reasoning.

**What gets measured:** the same as 001: s, the task-difficulty correlation, the pass rate per version, the tasks needed for 5, 10 and 20 points, cost per run, and the (underpowered) candidate verdict.

**Decision rule:** the same as 001's. Together with gpt-4o-mini's valid figures from 001:
- **Keep ADR-026's 100-task default** only if every provider's tasks needed for a 10-point gain falls within 75–125.
- **Otherwise, ADR-027 uses per-provider figures.**
- **A pass rate above 90% or below 10%** flags a ceiling or floor.

**What else this tests, and how far it goes:** whether the candidate's large negative effect in 001 survives once truncation is removed. This is a secondary question. The pre-registered expectation is that most of 001's −25 points disappears. But with 25 tasks, only effects of about 25 points or more are detectable, so a smaller remaining effect will read as inconclusive.

**No peeking:** nothing is analyzed until the schedule finishes.

## How to run

```bash
ruby .architecture/experiments/e2/self_check.rb
bundle exec ruby .architecture/experiments/e2/run.rb openrouter-002 --dry-run
bundle exec ruby .architecture/experiments/e2/run.rb openrouter-002 --budget 2.00
```

## Results (2026-12-24)

The schedule ran in full: 150 runs, every one scored, **0 truncated** (the validity condition held), no early look. Cost: **$0.065**. Output use: median 768 tokens, maximum 2,542. So 001's cap of 800 sat almost exactly at the median, which is why about half its answers were cut off. Raw data: `e2/results/summary-openrouter-002.json`, `manifest-openrouter-002.json` and `journals-002.tar.gz`, scanned for keys with no hits.

| | Claude Haiku 5.5, max_tokens 8,000 |
|---|---|
| Pass rate, current | **100%** (75/75) |
| Pass rate, candidate | **100%** (75/75) |
| s, task-difficulty correlation | 0, undefined (no variation to measure) |
| Candidate effect | 0 points |

### What it shows

1. **001's −25-point candidate effect on Haiku was entirely a truncation artifact.** Once replies weren't cut off, the edge-case instruction made no difference: 100% in both versions. This was the pre-registered expectation.
2. **The suite is at the ceiling for Haiku.** A pass rate above 90% trips the pre-registered ceiling rule, so its s and correlation aren't used to size anything. Measuring Haiku needs harder tasks.
3. **The verdict printed "reject",** because the interval (0, 0) rules out the 10-point minimum gain. At a ceiling that's mechanically true and uninformative. The runner should flag a ceiling or floor itself, rather than leave it to the write-up (#168).

## E2 overall (experiments 001 and 002)

| Provider | Valid figures | s | Correlation | Tasks for a 10-point gain |
|---|---|---|---|---|
| gpt-4o-mini | yes (001) | 0.26 | 0.83 | **71** |
| Claude Haiku 5.5 | no: truncated in 001, at the ceiling in 002 | n/a | n/a | n/a |

**By the pre-registered decision rule,** ADR-026's 100-task default is **not confirmed**:
- the one provider with valid figures needs fewer tasks (71);
- the other can't be sized on this suite.

**For ADR-027:**
- **Size verdicts per provider and kind of task, from a pilot.** There's no universal default. The no-pilot planning value (s = 0.39, about 160 tasks) is conservative for gpt-4o-mini here.
- **Assumptions:** the measured correlation (0.83) was below the assumed 0.95, but the smaller spread mattered more.
- **Settings are part of the composition:** `max_tokens` alone turned "no effect" into "−25 points".
- **A task suite is calibrated to a model.** The same 25 tasks are mid-range for gpt-4o-mini and trivial for Haiku. A shared suite can't size every provider, which is the research's "conditional on the suite" warning, seen in our own data.
