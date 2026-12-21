# How to send a notification

This guide shows how to deliver an asynchronous message from an external source
(such as a webhook, timer, or CI job) into a session with `Pea.notify/3`. You
need a running session; see [How to run an agent session](how-to-run-an-agent-session.md).

## Send a text notification

Call `Pea.notify/3` with the session, the message text, and `:source` to tag
where the message came from:

```elixir
{:ok, session} = Pea.start_session(model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M"))

:ok = Pea.notify(session, "The build finished: 3 tests failed.", source: "ci")
```

`:source` defaults to `"host"` when omitted. If the session is idle,
`Pea.notify/3` starts a turn immediately. If a turn is already running, the
notification is queued with any pending `Pea.send/2` messages in arrival order
and delivered before the next model call (or at the start of the next turn).

The model receives the notification as a user message prefixed with a
`[notification from <source>]` block.

## Send content blocks

To include images or multiple blocks alongside text, pass a list of
`t:Pea.Content.t/0` structs instead of a string:

```elixir
blocks = [
  Pea.Content.image(png_bytes, "image/png"),
  Pea.Content.text(" Layout regression on /checkout.")
]

:ok = Pea.notify(session, blocks, source: "ci")
```

## Match notifications in a subscriber

When the notification is recorded to the log, subscribers receive it in an
`{:entries, entries}` event as a `Pea.Session.Entry.Notification` struct. Add a
`handle_info/2` clause to your subscriber to inspect or display incoming
notifications:

```elixir
def handle_info(
      {:pea_session, _session, {:entries, [%Pea.Session.Entry.Notification{} = entry]}},
      session
    ) do
  IO.puts("[#{entry.source}] #{Pea.Message.text(Pea.Message.user(entry.content))}")
  {:noreply, session}
end
```

Background tasks report their output and exits the same way, with `source` set
to `"task:<id>"` (for example, `"task:t7qx2m"`). See
[How to run a background task](how-to-run-a-background-task.md).

## Interrupt or drop queued notifications

A notification queued during a turn does not interrupt the generation in
flight:

- To preempt the current turn and run queued notifications immediately, call
  `Pea.interrupt(session, :steer)`:

  ```elixir
  :ok = Pea.notify(session, "Deploy aborted by operator.", source: "ops")
  :ok = Pea.interrupt(session, :steer)
  ```

- To abort the current turn and discard all queued notifications and user
  messages, call `Pea.interrupt(session, :stop)`:

  ```elixir
  :ok = Pea.interrupt(session, :stop)
  ```

See [How to steer a running session](how-to-steer-a-running-session.md) for
more on turn interruption and message queueing.
