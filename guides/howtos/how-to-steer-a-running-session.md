# How to steer a running session

This guide shows how to send follow-up instructions to a busy session with
`Pea.send/2` and how to preempt or abort a turn in flight with
`Pea.interrupt/2`. You need a running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Queue messages during a turn

To steer a running session without cancelling its current step, call
`Pea.send/2` while the turn is in progress:

```elixir
{:ok, session} = Pea.start_session(model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M"))

:ok = Pea.send(session, "Read mix.exs and summarize it.")
:ok = Pea.send(session, "Skip the deps section.")
:ok = Pea.send(session, "Keep it to two sentences.")
```

When a session is busy, `Pea.send/2` queues the message in arrival order:

- A streaming model call already in flight is not interrupted.
- Before the session's next model call (for example, right after a tool batch
  finishes), all queued messages are appended to the log as separate user
  messages and included in that request:

  ```text
  user        "Read mix.exs and summarize it."
  assistant   tool_call read
  user        tool_result
  user        "Skip the deps section."
  user        "Keep it to two sentences."
  ```

- If the current turn finishes before another model call is needed, the queued
  messages immediately start the next turn.

`Pea.Runtime.Telemetry` emits `[:pea, :session, :steering, :released]` with the
number of released messages each time the queue is drained. If you want separate
turns rather than mid-turn steering, wait for `{:turn_end, _reason}` before
calling `Pea.send/2` again.

## Preempt a turn and steer immediately

Because queued messages wait for the current generation or tool batch to finish,
call `Pea.interrupt(session, :steer)` (or `Pea.interrupt(session)`) when you
want to cancel the work in flight and redirect the model right away:

```elixir
:ok = Pea.interrupt(session, :steer)
:ok = Pea.send(session, "Stop. Just show me mix.exs.")
```

`Pea.interrupt/2` cancels the active stream or shuts down the running foreground
tool batch (leaving background tasks running) and ends the turn with
`{:turn_end, :aborted}`. Any messages queued before or during the interrupt are
preserved and immediately start the next turn.

The log records the partial assistant message, a synthetic error result for any
unanswered tool call, and a `Pea.Session.Entry.Interruption` entry so the model
sees that its previous turn was interrupted:

```text
assistant   "Reading lib/pea/api.ex..."        (partial, stop_reason: :aborted)
tool_call   bash
user        "bash: the user interrupted the turn before this call answered"
user        "[the user interrupted the turn]"
user        "Stop. Just show me mix.exs."
```

Notifications sent with `Pea.notify/3` share the same queue and behave
identically; see [How to send a notification](how-to-send-a-notification.md).

## Abort a turn and discard queued messages

To cancel the current turn and clear any queued user messages and notifications
so no new turn starts, pass `:stop` to `Pea.interrupt/2`:

```elixir
:ok = Pea.interrupt(session, :stop)
```

The session records the `Pea.Session.Entry.Interruption` entry, drops the queue,
and stays `:idle`. Call `Pea.interrupt(session, :stop)` before
`Pea.stop_session/1` if messages may be queued and you do not want a future
resumed session to answer them on startup.

## Stop the session completely

To terminate the session process, cancel any in-flight turn, and stop all
background tasks, call `Pea.stop_session/1`:

```elixir
:ok = Pea.stop_session(session)
```

Use `Pea.interrupt/2` when you want to stop the current turn and keep the
session alive; use `Pea.stop_session/1` when you are finished with the session.
