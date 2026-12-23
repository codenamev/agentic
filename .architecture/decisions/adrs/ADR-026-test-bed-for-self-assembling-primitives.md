# ADR-026: agentic as the Test Bed for Self-Assembling Primitives

## Status

Accepted (2026-12-23)

Follows ADR-025 (the assembly loop, shipped in 0.5.0). Relates to the research agenda in `~/src/autogenetica/research-agenda-self-assembling-primitives.md`, which is outside this repo.

## Context

agentic stays on its trajectory toward self-assembling primitives (WORLD.md). But its primitives were designed before there was evidence about what they should be:

* `Capability`: a Ruby implementation plus a spec.
* `Composition`: sorted capabilities plus model and provider.
* The signature: inferred requirement names plus role.
* `CompositionLedger`: smoothed success rate; promotion after `min_runs` (default 1).
* `EvidenceCompositionStrategy`: deterministic choice, "untried before retired".

The landscape research of December 2026 found weaknesses that the 0.5 design can't rule out:

* **Single-run promotion is weak evidence.** The task's own success is not an independent verdict.
* **LLM runs are noisy.** One measured loop (pi-autoresearch) scores improvements against noise, but only as advice, and a verdict between two versions needs on the order of 100 tasks × 3 runs to detect about a 9-point gain (research agenda, Step 4 report "Proof under noise", derived rather than published).
* **Agents can tamper with their own evaluators.** 2026 preprints report it, though the often-quoted "about half of natural runs" comes from one preprint on two small models and may be an artefact of its harness, so it isn't a general rate. In another study, letting an agent see later git history moved a score from 78.8% to 57.3%.
* **Where knowledge sits may matter as much as what it says.** Vercel's figures (100% with an AGENTS.md index, 79% with a skill plus explicit instructions) are confirmed, but its arms didn't hold the knowledge fixed, so they motivate E3 rather than give an effect size (research agenda, Step 1 report "Units of composition"). Placement seems to matter mainly by deciding whether text is seen.
* **Teams of a single model may share blind spots, but diversity's benefit is unproven at equal cost.** All Purpose reports a mixed-model team winning 85% of matchups. That is company-reported, with no intervals and three attempts per problem, and its cost advantage holds against two of the single-model teams but not the cheapest. Mixed teams usually beat their average member, not their best, and no dollar-matched comparison against the best single model was found (research agenda, Step 11 report "Collective intelligence and monoculture").

A 13-step research agenda, followed by a synthesis step, is now asking what the primitives should be, for software systems in general. Its two deciding questions are whether parts compose (Step 2) and how much evidence a verdict needs (Step 4). Redesigning agentic's primitives before those answers exist would mean guessing twice.

## Decision

agentic becomes the first test bed for those questions. It measures before it redesigns.

1. **Freeze the primitives until the synthesis.**
   * No redesign of `Capability`, `Composition`, the signature, `CompositionLedger` scoring or promotion, or `EvidenceCompositionStrategy` until the agenda's Step 14 report exists and a follow-up ADR (027) decides what changes.
   * Bug fixes, removals of dead code (#150), and hygiene (#95, #76) continue.
   * Additive changes that an experiment needs are allowed, if they change no defaults.
2. **Build a trial runner** (#154).
   * `Agentic::Trials`, with the CLI command `agentic trial SUITE --matrix MATRIX`.
   * **Suite:** a task suite (JSON or YAML). Each task has input, optional assertions, and a `held_out` flag.
   * **Matrix:** a matrix of conditions with named factors. Each factor's levels can be: capabilities on or off; instruction fragments; `{model, provider}` pairs; and where a piece of knowledge is placed (capability, instructions, or input).
   * **Repetitions and seed:** each condition runs `--repetitions N`, with a recorded seed.
   * **Designs:** full or fractional factorial, balanced and randomized, so each run informs every factor and pairwise interactions can be estimated. Leave-one-out ablation is available but isn't the default.
   * **Power first:** before any live run, the runner prints the design's minimum detectable effect (main effect and pairwise interaction), computed from N, the number of conditions and a baseline pass rate. It refuses a live run whose detectable effect is larger than the experiment's declared effect of interest, unless `--underpowered` is passed and recorded. As a rough guide (from the research agenda's Step 2 report, "Composability and interference": its own calculation, not a published figure): at a 50% pass rate and 80% power, a 5-point main effect needs about 3,000 runs across the design, and a 5-point interaction about 12,500.
   * **Output:** one journal per trial in a trials directory, plus a summary. Every trial's journal records which factor levels were used, and each part's version and mount point (where it was placed), plus whether it was seen and opened, so results can be pooled across experiments later.
   * **The summary:**
     * Per condition: pass rate and a bootstrap confidence interval that resamples by task (repeated seeds aren't new tasks). Median absolute deviation is not used on pass/fail data, where it is usually zero.
     * Effects in both percentage points and log-odds, since the scale can change whether parts look additive.
     * Model comparison by error on held-out assemblies (leave-one-assembly-out), not in-sample fit. A "dominant part only" baseline is available, so a high additive fit can't hide a single part doing the work.
     * For factorial designs, main effects plus pairwise interactions, each with its uncertainty. Shapley-style attributions are never reported alone, since they can't tell additive, AND, OR and XOR-type interactions apart.
     * Effects are labeled as conditional on the composition set, models and task suite, not as fixed properties of a part.
     * Total tokens and cost, using the journal fields from 0.5.
   * **The judge is out of the candidate's reach.** Assertions and scorers come from the suite and run after the task, in the runner. They are never placed in a prompt or handed to the candidate's tools. A model judge, if used, is a separate configuration with its own model, recorded per trial.
   * **Trials observe; they don't act.** The runner never folds into the ledger by default; `--fold` makes that explicit.
   * **Budgets:** every live run declares `--budget USD`. The runner stops starting new trials once the journaled cost reaches the budget. Unknown cost counts toward the budget at the suite's declared estimate, never as zero.
3. **Run experiments as tracked work.**
   * Each experiment is a GitHub issue labeled `experiment`, with a hypothesis, method, metric and kill criterion, linked to its agenda step.
   * Each result is written to `.architecture/experiments/NNN-<name>.md`: the setup, the raw summary, and the conclusion, including "inconclusive". The trial journals are kept or archived beside it.
4. **Diversity by default.** Live experiments use at least two model families or providers where the budget allows. A finding from one model is reported as such. This is the research agenda's anti-monoculture rule, applied to our own evidence.
5. **ADR-027 decides the redesign.** After the Step 14 synthesis, a new ADR proposes changes to the primitives, citing the experiments that support each one. If the experiments contradict the synthesis, the ADR says so and doesn't adopt the synthesis's proposal.

6. **Verdicts between two versions** (the default whenever the runner or, later, the ledger promotes or rejects; from the Step 4 report "Proof under noise", derived by the research, not a published standard):
   * **Count:** 100 independent tasks × 3 runs per version per task, with both versions run fresh and interleaved. This detects about a 9-point gain when a change helps tasks evenly, and 12–15 points when it reshuffles which tasks pass.
   * **Statistic:** the per-task pass-rate difference, averaged, with its standard error across tasks.
   * **Test:** a task-level sign-flip permutation test, two-sided at 5%. With one run per task, an exact McNemar test.
   * **The rule and the minimum worthwhile gain are fixed before running.** No early stopping on repeated looks unless the design is sequential: five uncorrected peeks raised false positives from 5% to about 14% in simulation.
   * **Choosing among many candidates:** screen loosely, then confirm one winner on fresh runs and unseen tasks. Only the confirmation is reported as the verdict.
   * **Outcomes:** promote, reject, or **inconclusive**. Inconclusive is a first-class result, never rounded to either side.
   * **The scorer runs in a separate process** that the builder can't read or edit, with no access to git history after the trial's starting point.
   * **Every verdict records what it's valid for:**
     * the exact model version, provider, host, API version and settings (a model name isn't enough, since providers reroute names);
     * the judge's version and its known error rate;
     * a limit of validity: where, for how long and for how many uses the claim holds.

     An expired verdict is "unknown", not "failed" (research agenda, Step 6 report "Drift and durability of proof"). Holding up across providers isn't treated as evidence that an improvement lasts; it's only a filter against overfitting.

## The first experiments

| # | Agenda step | Question | Needs |
|---|---|---|---|
| E1 (#156) | 2 | Do parts compose additively? | Trial runner (factorial) |
| E2 (#155) | 4 | How noisy are runs, and how many repetitions does a verdict need? | Trial runner (repetitions) |
| E3 (#157) | 1 | Does where knowledge is placed (capability, instructions, input) change results? | Trial runner (placement factor) |
| E4 (#158) | 6 | Is replay divergence on a new model version an early warning that a verdict has drifted? | Trial runner, recorded journals, replay mode |
| E5 (#159) | 11 | Does a mixed-model team beat the best single model at the same budget, through lower joint failure? | Trial runner (model factor, dollar cap per task) |
| E7 (#161) | synthesis rank 2 | Does the gate tell a good change from a bad one, and stop planted faults and cheats? | Trial runner (verdict mode), outside author for planted candidates |
| E6 (#162) | synthesis rank 1 | Do assembled, proven parts beat simply trying again at equal cost? | Trial runner; E7 passed first |

E2 comes first: its noise estimate sets the repetition count for the others. Then E7, then E6: an E6 loss counts only if the gate has already passed E7 (research synthesis, "Self assembling primitives synthesis"). The trial counts needed to detect small effects are large, so each experiment declares its effect of interest and budget before running, and reports what it could and couldn't detect.

## Consequences

### Positive
* Primitive changes in 0.6+ will rest on measurement, not on the metaphor. That's the doctrine's "evolution must be demonstrated, not declared", applied to agentic itself.
* The trial runner is useful on its own, as regression and A/B testing for any agentic plan, whatever the research concludes.
* Every experiment leaves a reproducible record: journals, summaries, written results.

### Negative
* Feature work on the loop waits for the research, possibly for weeks.
* Live experiments cost money. Budgets bound it, but someone has to approve each live run.
* The trial runner adds code to a gem that WORLD.md wants small. That's justified by five concrete users, the experiments above.

### Open
* Where trial journals live long-term: in the repo, or archived as release assets.
* The verdict default rests on an unmeasured assumption: a 0.95 correlation of task difficulty between two versions. E2 measures it per provider. If it is much lower, the default task count rises.
