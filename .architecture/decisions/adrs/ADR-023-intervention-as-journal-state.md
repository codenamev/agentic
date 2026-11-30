# ADR-023: Human Intervention as Journal State

## Status

Proposed

Depends on #21 (journal resume). Tracks #101.

## Context

The orchestrator already knows when to stop for a human. `requires_intervention?` (`plan_orchestrator.rb:364`) flags `AuthenticationError`, `PermissionDeniedError` and `ConfigurationError`, and `handle_task_failure` holds every dependent when it fires. Then `request_human_intervention` (`plan_orchestrator.rb:806`) logs one warning and returns. The comment says it "would integrate with the yet-to-be-implemented human intervention system."

That system exists and can't do the job. `lib/agentic/human_intervention/` is 3,111 lines. Its store is an in-memory hash (`portal.rb:299`) with two background threads for cleanup and stats. Every `agentic intervention` subcommand builds a fresh `Portal.new` (`cli/human_intervention_commands.rb:336`), so `list` sees an empty hash and `respond ID` can't find the request `list` would have shown. Each CLI call is a new process. A request can't outlive the process that made it, which is exactly the case where a human gets involved: they answer later, from somewhere else.

Meanwhile agentic already owns a durable, fsync'd, cross-process-locked event log: `ExecutionJournal`. `replay` rebuilds `completed_task_ids`, `outputs` and `failures`, and #21 turns that into resume. RubyLLM 2.2 reached the same shape from the other direction ("`ask` in a tool pauses the call with no process waiting, and `execute` runs again with the answer"), and had to add a table to get it. We don't.

## Decision Drivers

* An intervention must survive process exit; the human is slower than the run.
* One durable store, not two. The journal is already the source of truth for crash recovery.
* Plan-as-data: the paused task plus its dependents is the set resume already re-runs.
* Don't break `agentic intervention` users without a deprecation window.

## Decision

A run that needs a human pauses by writing to the journal and exiting cleanly. Resume carries the answer back in.

1. **Pause event.** When `requires_intervention?` is true, the orchestrator records `task_awaiting_human` with `task_id`, `description`, `error_type`, `message`, and an optional `question` (a task or agent may supply one; otherwise the failure message is the question). The task gets status `:awaiting_human`, not `:failed`. Dependents stay held. Independent tasks keep running to completion.
2. **Plan status.** If any task is awaiting a human when the scheduler drains, `plan_completed` records `status: "awaiting_human"`. Callers branch on it the same way they branch on `:partial_failure`.
3. **Replay.** `ReplayedState` gains `awaiting_human` (task id to `{question, error_type, message, at}`). A later `task_succeeded` or `task_human_answered` for the same id clears it. Unknown events stay tolerated, so old readers keep working on new journals.
4. **Resume payload.** `execute_plan(resume_from: state, answers: {task_id => String})`. For each answered task the orchestrator records `task_human_answered` (task id, answer, `answered_by` when known), then re-runs the task with the answer added to its input under `human_response:`. Unanswered awaiting tasks stay paused and the run ends `awaiting_human` again. An answer for a task that isn't awaiting raises `ArgumentError` before anything runs.
5. **CLI.** `agentic resume JOURNAL --answer TASK=TEXT` (repeatable) and `agentic pending JOURNAL` to list open questions. Both read the journal, so they work from any process.
6. **Double submit.** Resume takes the journal's `flock` for the claim: it re-replays under the lock and refuses if the task already has a `task_human_answered` or `task_succeeded`. Two people answering the same question get one run and one clear error.
7. **Tool-level questions (amendment).** Points 1–6 cover pauses the orchestrator can see: a task fails with an auth, permission or config error. They can't see the other kind, where a tool inside an agent's chat needs a human mid-call ("approve this write", "pick one of these three"). RubyLLM 2.2 already models that one: `requires_approval`, `Tool#ask(message, choices:)`, `chat.pending_questions`, `approve`/`decline`/`answer`, then `complete` re-runs `execute` with the answer. We use those primitives and don't rebuild Portal's approval and choice kinds. The journal stands in for the database RubyLLM's docs assume:
   * When an agent's chat ends with pending questions, the task records `task_awaiting_human` with `questions:` (one entry per pending question: `id`, `kind` of `approval` or `input`, `message`, and `choices` or `fields` when present) plus `chat_state:`, the chat's messages and tool-call state as JSON. `question` stays as a one-line summary, so old readers still have something to show.
   * Resume accepts `answers: {task_id => String | {question_id => value}}`. A String still means the task-level answer from point 4. A Hash is routed to the rebuilt chat: approvals as `approve`/`decline(note)`, everything else as `answer(id, value)`. Then `complete` runs.
   * The rebuilt chat gets its state from a journal-backed subclass of `RubyLLM::Chat::ToolCallState`, the same seam RubyLLM's ActiveRecord integration overrides (`input`/`record_input`/`decision`/`record_decision`). No ActiveRecord, no second store.
   * A tool-level question that a human never answers behaves like any other awaiting task: dependents held, run ends `awaiting_human`.

   * In file generation, a denied tool call ends the task as `:declined` and writes no files, even if the reply parses. The run records `task_declined`, not `task_failed`. A resume restores it (by id, then by description) without running the task or asking again. Dependents are skipped, even with `on_failure: :continue`. With no failed, paused or canceled task, the plan ends `declined`. Tasks that don't generate files still send the denial back to the model and can complete.
   * Two limits. From reading the code (not tested): after a crash between `task_human_answered` and `task_declined`, a resume probably asks again. Because of the description match, two tasks with the same description would both be restored as declined.

   A spike against ruby_llm 2.2.3 confirmed the round trip offline. Process 1 paused on one `ask` with choices and one `requires_approval`, then dumped state. Process 2 restored it, saw both questions in `pending_questions`, answered one, approved the other, and `complete` produced both tool results. `ToolCallState` is undocumented, so we pin `ruby_llm ~> 2.2` and add a contract spec that fails loudly if its interface moves.

**Architectural Components Affected:**
* `PlanOrchestrator`: `request_human_intervention` writes the pause; new `:awaiting_human` task and plan status; `answers:` on `execute_plan`
* `ExecutionJournal`: two event types, `awaiting_human` on `ReplayedState`, a claim helper
* CLI: `resume --answer`, `pending`; `intervention` subcommands deprecated
* `HumanIntervention::Portal`: deprecated, then removed

**Interface Changes:**
* New: `execute_plan(..., answers:)`, `ReplayedState#awaiting_human`, `PlanResult` status `:awaiting_human`, journal events `task_awaiting_human` and `task_human_answered`
* Deprecated: `Agentic::HumanIntervention::Portal` and `agentic intervention *`

## Consequences

### Positive

* An intervention survives restarts, machine changes and days of waiting, for free.
* `requires_intervention?` finally has a consumer.
* About 3,100 lines of unreachable code and two idle threads go away at the end of the deprecation.
* The journal stays the only record of what a run did, including what a human said.

### Negative

* Answers are plain text in the journal. Anyone who can read the journal can read them. Same exposure as task outputs today, but worth stating in the docs.
* Interventions are scoped to a journal. Running without `--journal` can't pause durably; that run fails the task as it does today and says why.
* No push notification. Something outside agentic has to watch for `awaiting_human` and tell a person.

### Neutral

* Portal's richer request kinds don't come over as Portal code. Approval and choice lists come back through RubyLLM's tool primitives (point 7), in the same `task_awaiting_human` event. Priorities don't come back at all; nothing has asked for them.
* `chat_state` makes the pause event larger, and it holds the conversation so far. That's the same exposure as answers (see Negative), just more of it.

## Implementation

**Phase 1: pause and resume (after #21 merges)**
* Journal events + `ReplayedState#awaiting_human`, with replay specs for old journals
* Orchestrator pause path and `answers:` resume, claim under `flock`
* `agentic resume --answer`, `agentic pending`

**Phase 1b: tool-level questions (after the RubyLLM backend lands)**
* Journal-backed `ToolCallState` subclass + contract spec against the pinned ruby_llm
* `questions:`/`chat_state:` on the pause event, Hash answers on resume
* `pending` prints choices and fields; `--answer TASK.QUESTION=VALUE` for the CLI

**Phase 2: Portal deprecation**
* `Portal.new` and `agentic intervention *` warn once per process and point at `pending` / `resume --answer`
* CHANGELOG entry; one minor release with the warning

**Phase 3: removal**
* Delete `lib/agentic/human_intervention/` and its CLI in the next minor after Phase 2 ships

## Alternatives Considered

### Wire the orchestrator into the Portal

The smallest diff, and the wrong one. The store dies with the process, so the human can't answer from a second CLI call. Making Portal durable means building a second journal.

### A separate SQLite store for interventions

Durable, but it splits one run's history across two files that can disagree after a crash. The journal is already fsync'd and locked.

## Validation

* A spec that pauses a run, exits, replays the journal in a fresh orchestrator, answers, and asserts the answer reached the task input and the dependents ran.
* A spec that submits the same answer twice from two processes and asserts exactly one re-run.
* A live CLI run: `execute --journal`, hit an auth failure on purpose, `pending`, `resume --answer`.
* A spec where a tool calls `ask` with choices and another needs approval: the run pauses, a fresh process replays the journal, answers both, and both tool results reach the agent's output.
