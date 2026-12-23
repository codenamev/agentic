# Experiment 001: E2 noise pilot (#155)

**Status:** run 2026-12-23. gpt-4o-mini: valid. Claude Haiku 5.5: invalid for sizing (confounded by the output-token cap; see Results). Pre-registered 2026-12-23. Everything in "Fixed before running" is decided before any data exists; changing it afterwards means a new experiment number.

**Question:** how noisy are agentic runs on each provider, and how many tasks does a two-version verdict need? ADR-026's verdict default (100 tasks × 3 runs, detecting about 9 points) assumes a per-task-difference SD of about 0.39 and a 0.95 correlation of task difficulty between versions. No published source measures either for commercial providers. This pilot measures both.

## Fixed before running

**Tasks:** 25 Ruby method-writing tasks, defined in `e2/tasks.rb`, with 144 hidden test cases.
- **Tests are hidden:** they appear only inside `e2/score.rb`, which the candidate never sees.
- **What a pass means:** all of a task's hidden cases pass.
- **How the tests were checked:**
  - `e2/self_check.rb` runs the real scorer, the way a trial does, against three answers for every task: a reference solution, which must pass; a wrong answer, which must fail; and an answer with no code, which must fail. It succeeds on all 25.
  - Two hidden cases were removed beforehand as unfair to their prompts: lowercase Roman numerals, and a rounding tie in `time_ago`.

**Grading safety:** the candidate's code never runs on the host. The scorer pipes it into a throwaway `ruby:3.4-alpine` container with no network, no mounts, a read-only filesystem, 256 MB of memory, 1 CPU, 64 processes, and a 10-second limit (60 seconds on the host side). The scorer itself runs as ADR-026 requires: in a separate process, with only `PATH` set and no git history, and its SHA-256 is fixed at the start.

**Versions** (verdict design, interleaved per task and repetition):
- **current:** "Write the requested Ruby method."
- **candidate:** current plus one instruction fragment, `edge-cases` v1: list the edge cases the description implies (empty input, invalid input, boundaries, unusual formats), then make sure the method handles each one. This is a real change a builder might make, not a self-comparison. A self-comparison would show only run noise, never reshuffling.

**Providers,** run separately, with one matrix each and nothing else differing:
- `gpt-4o-mini` (OpenAI);
- `anthropic/claude-haiku-5.5` (via OpenRouter).

Both use the provider's default temperature and `max_tokens` 800, so the pilot measures realistic noise.

**Size:** 25 tasks × 3 runs × 2 versions = 150 runs per provider, 300 in total. The seed is `20261223`. The pilot is deliberately underpowered for a verdict (it can only detect about 25 points), and that's recorded with `--underpowered`. Its job is to size the real verdicts, not to be one.

**Budget:** a cap of $2.00 per provider, enforced by the runner. The expected cost is far lower, under $0.10 in total, based on the smoke test's measured cost per run; the #155 figure of about $150 assumed $0.50 a run. An unpriced run counts at the suite's estimate of $0.002, never at 0.

**What gets measured, per provider:**
- **s:** the SD of the per-task differences in pass rate between versions.
- **The task-difficulty correlation** between versions.
- **The pass rate per version,** with a task-resampled interval.
- **Tasks needed** = 7.85 × s² / gain² × 1.33, for gains of 5, 10 and 20 points.
- **Cost per run.**
- **The verdict on the candidate:** promote, reject or inconclusive. It's reported, but it isn't a decision, because the pilot is underpowered.

**Decision rule** (from #155):
- **Keep ADR-026's default unchanged** if every provider's measured s and correlation put the tasks needed for a 10-point gain within ±25% of 100 (that is, 75–125 tasks).
- **Otherwise, ADR-027 uses the measured per-provider figures.**
- **Flag a ceiling or floor:** if a version's pass rate on a provider is above 90% or below 10%, that provider's s is reported as limited by the ceiling or floor, not used to size anything, and a harder or easier task set is needed before its figures count.

**No peeking:** nothing is analyzed until both providers' schedules finish. There is no early stopping.

## How to run

```bash
ruby .architecture/experiments/e2/build.rb        # regenerates suite.yml and score.rb from tasks.rb
ruby .architecture/experiments/e2/self_check.rb   # must print ok before any live run
bundle exec ruby .architecture/experiments/e2/run.rb openai     --dry-run
bundle exec ruby .architecture/experiments/e2/run.rb openrouter --dry-run
bundle exec ruby .architecture/experiments/e2/run.rb openai     --budget 2.00
bundle exec ruby .architecture/experiments/e2/run.rb openrouter --budget 2.00
```

Output goes to `trials/e2-<provider>/`, which is git-ignored. The summaries, manifests and an archive of every trial journal are in `e2/results/`.

## Limits known in advance
- **One language, one kind of task** (small Ruby methods). The figures hold for that kind of task and these two models, not as general constants.
- **Two providers, both small, cheap models.** Larger models may be less noisy, or hit the ceiling.
- **The judge is deterministic** (executable tests), so its error rate is recorded as 0. Unfair hidden cases are the remaining judge risk; the self-check and the prompt review addressed the ones found.

## Results (2026-12-23)

Both schedules ran in full: 150 runs per provider, every run scored, none failed to complete, no early look. Total cost was **$0.067** ($0.015 for gpt-4o-mini, $0.052 for Claude Haiku 5.5). The pass rates (40–65%) show no ceiling or floor by the pre-registered test. Raw data: `e2/results/` (summaries, manifests, and every trial journal in `journals.tar.gz`, scanned for keys with no hits).

| | gpt-4o-mini | Claude Haiku 5.5 |
|---|---|---|
| Pass rate, current | 53.3% (95% CI 36.0–69.3) | 65.3% (48.0–81.3) |
| Pass rate, candidate | 49.3% (33.3–66.7) | 40.0% (22.7–57.3) |
| s (SD of per-task differences) | **0.26** | 0.36 |
| Task-difficulty correlation between versions | **0.83** | 0.68 |
| Tasks needed: 5 / 10 / 20 points | 284 / **71** / 18 | 553 / 139 / 35 |
| Candidate effect | −4.0 points, 95% CI −14.2 to +6.2, p = 0.62 | −25.3 points, CI −39.6 to −11.1, p = 0.002 |
| Verdict | reject: the interval rules out the 10-point minimum gain | reject |

### The Haiku result is a confound, not a finding about code

Found after the run, by looking at why Haiku failed. This is exploratory, not pre-registered.

- **Every Haiku failure hit the output cap.** A failing answer used exactly 800 output tokens, the pre-registered `max_tokens`, but showed only 200–500 characters. Claude Haiku 5.5 spends most of its output budget on hidden reasoning, so the visible method was cut off mid-line and couldn't load.
- **Every Haiku answer that stayed under the cap passed:** 49 of 49 for current, 30 of 30 for candidate.
- **The candidate made Haiku reason longer,** so it hit the cap more often: 45 of 75 runs against 26 of 75.
- **So the −25 points measures an interaction** between the instruction and the token cap: a harness setting, not code quality.
- **gpt-4o-mini never reached the cap** (0 of 150), so its figures are unaffected.

By the pre-registered rule, Haiku's s and correlation are **not used to size anything**. The rule anticipated ceilings and floors, not truncation, so this is recorded as a design gap, not reinterpreted.

### What the decision rule says

- **gpt-4o-mini (valid):** 71 tasks for a 10-point gain is below the 75–125 range. ADR-026's default of 100 is somewhat conservative for this model and this kind of task. The measured correlation, **0.83**, is below the assumed 0.95, but the per-task spread is also smaller than assumed (s = 0.26 against 0.39), and the spread dominates.
- **Claude Haiku 5.5:** no valid figure until it's re-run with the cap fixed.

So **ADR-026's default isn't confirmed for both providers.** ADR-027 should use per-provider figures, measured on the kind of task in question.

### Lessons for the trial runner and for ADR-027

1. **A truncated answer was recorded as "completed".** The runner doesn't record why a response ended (`finish_reason`). A response stopped by the length limit should be its own outcome, not a completion or a pass (#166).
2. **Harness settings are parts too.** The candidate's effect on Haiku operated entirely through the output budget. That's an instance of the research's warning that part effects are conditional on the harness. Settings such as `max_tokens` belong in the composition record and in every verdict's validity scope.
3. **Reasoning models need an output budget that covers reasoning,** or a reasoning-effort control. A fixed `max_tokens` chosen for non-reasoning models is a hidden confound.

### Next

- **Experiment 002:** re-run the Haiku arm with an output budget large enough that no run is truncated, and a truncation check pre-registered as a validity condition. Same tasks, versions and seed.
- **Before E7 and E6:** fix the runner's truncation handling (#166).
