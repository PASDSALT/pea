# Core and runtime

This page explains why Pea divides an agent session into a pure functional core
(`Pea.Core`) and a stateful OTP process runtime (`Pea.Runtime.Server` and
`Pea.Runtime.SessionSupervisor`), and how the two layers interact during a
turn. It is useful for anyone reasoning about session concurrency, steering,
fault tolerance, or testing.

## Functional core, imperative shell

An agent loop coordinates several asynchronous, failure-prone activities at
once: streaming HTTP responses from a model provider, running parallel and
sequential tool calls, compacting long histories, backing off between retries,
fielding mid-turn user messages, and supervising background tasks.

If the rules that decide *what the agent should do next* are interleaved with
`receive` loops, process monitors, timers, and storage calls, both become hard
to change or test. Testing a single edge case—such as what happens when a model
call overflows the context window, compaction returns `:noop`, and a user
message was queued in the meantime—would require spinning up processes and
mocking HTTP streams.

Pea separates decision-making from execution along a strict boundary:

- **`Pea.Core` (the functional core)** holds the conversation rules. Its single
  entry point, `Pea.Core.step/2`, takes an immutable `Pea.Core.State` and a
  `t:Pea.Core.input/0` value and returns `{effects, next_state}`. It performs no
  I/O, spawns no processes, reads no clocks, and knows nothing about OTP.
- **`Pea.Runtime.Server` (the imperative shell)** is a `:gen_statem` process
  that owns a `Pea.Core.State`, executes the `t:Pea.Core.Effect.t/0` values
  returned by `Pea.Core.step/2`, feeds the results back into `Pea.Core.step/2`,
  and broadcasts events to subscribers.

## How a turn flows between Core and Runtime

Every turn is a cycle of inputs into `Pea.Core.step/2` and effects carried out
by `Pea.Runtime.Server`:

```text
  Input ({:user_message, _}, {:model_result, _}, {:tool_results, _}, ...)
    │
    ▼
┌───────────────────┐
│  Pea.Core.step/2  │  pure function: (State, input) -> {[Effect], State}
└───────────────────┘
    │
    ▼
  Effects ([{:emit, entries}, :call_model | {:run_tools, calls} | :compact | {:halt, reason}])
    │
    ▼
┌──────────────────────┐
│  Pea.Runtime.Server  │  :gen_statem: persists entries, runs streams/tasks,
└──────────────────────┘  broadcasts events, feeds completion back as the next input
```

There are only five effects in `Pea.Core.Effect`:

1. `{:emit, entries}` — append these new `Pea.Session.Entry` structs to
   `Pea.Storage` and broadcast `{:entries, entries}` to subscribers.
2. `:call_model` — stream a generation from the session's `Pea.Model` using the
   current context.
3. `{:run_tools, calls}` — execute a batch of `Pea.Content.ToolCall` structs
   through `Pea.Tool.Runner`.
4. `:compact` — run the session's `Pea.Compactor` strategy against the active
   context entries.
5. `{:halt, reason}` — end the turn and emit `{:turn_end, reason}`.

Notice that `{:emit, entries}` is always returned alongside the action that
follows it. When `Pea.Runtime.Server` receives a list of effects from
`Pea.Core.step/2`, it enqueues them as `:gen_statem` `:next_event` internal
events. Because `:gen_statem` processes internal events before any external
messages in its mailbox, `{:emit, entries}` is guaranteed to persist to
`Pea.Storage` and notify subscribers *before* the subsequent `:call_model`,
`{:run_tools, _}`, `:compact`, or `{:halt, _}` effect begins.

## Why `Pea.Runtime.Server` is a `:gen_statem`

While `Pea.Core` tracks the *log state* of the conversation, `Pea.Runtime.Server`
tracks the *execution state* of the process:

- `:idle` — waiting for a user message or notification to start a turn.
- `:streaming` — a model request is in flight and streaming `Pea.API.Event`s.
- `:cancelling` — an interrupt was requested while streaming; the server has
  cancelled the stream and is waiting for its terminal event.
- `:executing_tools` — a tool batch is running in a supervised task.
- `:compacting` — a compaction strategy is running in a supervised task.
- `:backing_off` — a transient model error occurred and a state timeout is
  waiting to retry the request.

Using `:gen_statem` rather than `GenServer` makes these states first-class:

- **State-dependent message handling.** The same external event—such as a user
  message, a background task notification, or an interrupt—behaves differently
  depending on what is currently in flight. In `:idle`, a user message starts a
  turn immediately. In `:streaming`, `:executing_tools`, or `:compacting`, it is
  appended to `queued_messages`. In `:backing_off`, nothing is in flight on the
  wire, so the message drains the queue into the log immediately and cancels the
  retry timer by transitioning to a new model call.
- **Exhaustive interrupt handling.** `Pea.Runtime.Server` defines an explicit
  `{:interrupt, reason}` clause for each state rather than a catch-all. In
  `:streaming`, it cancels the HTTP stream and moves to `:cancelling` to await
  the partial message; in `:executing_tools` or `:compacting`, it shuts down the
  foreground task; in `:backing_off`, it abandons the timer and records the
  interruption immediately.
- **Non-blocking status inspection.** Through `:gen_statem`'s `:state_enter`
  callback, every state transition updates the session registry. Callers can
  check `Pea.status/1` at any time by reading the registry in ETS without sending
  a synchronous message that would queue behind work in the server's mailbox.

## What lives in the runtime vs. the core

A key design question is which concerns belong in `Pea.Core` and which belong in
`Pea.Runtime.Server`:

- **Retries stay in the runtime.** When a model call fails with a transient
  rate-limit or transport error, `Pea.Runtime.Server` consults `Pea.Retry.next/3`
  and enters `:backing_off`. `Pea.Core` is never told about failed attempts that
  will be retried, so the session log stays clean of transient retry noise. Only
  when the retry policy gives up does `Pea.Runtime.Server` pass the failed
  `Pea.Message.Assistant` to `Pea.Core.step/2` to record an error entry and halt
  the turn.
- **Queueing stays in the runtime; draining goes through the core.** While a
  generation or tool batch is in flight, `Pea.Runtime.Server` buffers incoming
  user messages and notifications in arrival order. Right before executing a
  `:call_model` effect (or when releasing the turn at `:halt`), the server
  passes the entire batch to `Pea.Core.step(core, {:queued, inputs})`. That
  single step emits all queued entries in sequence and plans one model call (or
  preflight compaction) against the combined context.
- **Compaction decisions live in the core; compaction execution lives in the
  runtime.** `Pea.Core` decides *when* to compact—both proactively before a
  model call via `Pea.Core.State.should_compact?/2` and reactively after a
  `:context_overflow` result—and what to do when compaction returns `:noop` (call
  the model if it was a preflight check; halt if it followed an overflow).
  `Pea.Runtime.Server` simply runs `Pea.Compactor.compact/3` inside a supervised
  task and hands the result back as `{:compaction, result}`.

## Supervision and fault recovery

Each session runs inside its own `Pea.Runtime.SessionSupervisor` with a
`:one_for_all` strategy and up to four children started in order:

1. The session's environment worker (when `:env` is configured) — owns the
   session's `Pea.Env` so it starts first and stops last.
2. A `DynamicSupervisor` for the session's `Pea.BackgroundTask` processes.
3. A `Task.Supervisor` for foreground tool batches and compactions.
4. `Pea.Runtime.Server` — marked `significant: true` and `restart: :transient`.

Foreground tool batches and compactions run as `async_nolink` tasks under the
session's `Task.Supervisor`. If a tool raises or exits abnormally, it does not
crash `Pea.Runtime.Server`; instead, `Pea.Tool.Runner` (or the server's `:DOWN`
handler) turns the crash into an error `ToolResult` so every `ToolCall` in the
log still gets an answer and the model can react to the failure.

If `Pea.Runtime.Server` itself crashes, the `:one_for_all` supervisor tears down
any in-flight tasks and restarts the session tree. On `init/1`, the new
`Pea.Runtime.Server` reads the persisted log from `Pea.Storage`, reconstructs
`Pea.Core.State`, and enqueues an internal `:resume` event:

- If the log's last entry is an answered `AssistantMessage` or `Interruption`,
  `Pea.Core.step(state, :resume)` returns `[]` and the session waits in `:idle`.
- If the session crashed while tool calls were unanswered, `:resume` returns
  `[{:run_tools, calls}]` for the outstanding calls.
- If the session crashed after recording a `UserMessage`, `Notification`,
  `ToolResult`, or `Compaction` before the model replied, `:resume` plans the
  next model call.

Because every entry is persisted to `Pea.Storage` before the next effect runs, a
restarted session resumes from the exact step where it died.

## Where to go next

- Read [The session log and context](the-session-log-and-context.md) for how
  entries are structured and projected into model requests.
- Read [Environments](environments.md) to see how `Pea.Env` fits into the
  session supervision tree.
- See [How to run an agent session](../howtos/how-to-run-an-agent-session.md) and
  [How to steer a running session](../howtos/how-to-steer-a-running-session.md) for
  practical guides on starting, supervising, and steering sessions.
- Consult `Pea.Core`, `Pea.Core.State`, `Pea.Core.Effect`,
  `Pea.Runtime.Server`, and `Pea.Runtime.SessionSupervisor` for API details.
