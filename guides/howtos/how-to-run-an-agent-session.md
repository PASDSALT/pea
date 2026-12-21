# How to run an agent session

This guide shows how to start an agent session, stream its events in a
subscriber process, give it tools, persist and resume its conversation log, run
it under your own supervision tree, and handle turn errors.

## Start a session and receive events

`Pea.start_session/1` starts a session process, subscribes the calling process
to its events, and returns `{:ok, session_id}`. Starting a session inside a
`GenServer`'s `init/1` subscribes that server so it can handle session events in
`handle_info/2`:

```elixir
defmodule MyApp.Assistant do
  use GenServer

  def start_link(model), do: GenServer.start_link(__MODULE__, model)

  def ask(assistant, text), do: GenServer.cast(assistant, {:ask, text})

  @impl true
  def init(model) do
    Pea.start_session(system: "Answer in one sentence.", model: model)
  end

  @impl true
  def handle_cast({:ask, text}, session) do
    :ok = Pea.send(session, text)
    {:noreply, session}
  end

  @impl true
  def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
    IO.write(delta)
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, {:turn_end, _reason}}, session) do
    IO.puts("")
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
end

model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
{:ok, assistant} = MyApp.Assistant.start_link(model)
MyApp.Assistant.ask(assistant, "What is a fold in functional programming?")
```

Every message delivered to a subscriber has the shape
`{:pea_session, session_id, event}`, where `event` is either a streaming
`t:Pea.API.Event.t/0` or one of the session's lifecycle events:

```elixir
:turn_start                     # a turn started; its entries follow
{:queued_messages, inputs}      # the queue changed; inputs is all of it, oldest first
{:entries, entries}             # new Pea.Session.Entry structs recorded to the log
{:tool_output, id, chunk}       # incremental output from a running tool call
{:retrying, attempt, delay_ms}  # a failed model call will retry after delay_ms
{:turn_end, reason}             # the turn finished (t:Pea.Core.Effect.halt_reason/0)
{:task_started, id, info}       # a background task started
{:task_output, id, chunk}       # incremental output from a background task
{:task_stopped, id, reason}     # a background task exited
```

A turn that invokes tools may emit multiple `:message_end` events (one per model
call) before finishing with a single `{:turn_end, :stop}` event. Sending another
message with `Pea.send/2` continues the conversation with the accumulated
history.

## Give the session tools

Pass tool modules (or `{module, opts}` tuples) in `:tools` and the workspace
directory in `:root`. The session declares the tools to the model, validates and
executes any tool calls the model makes, records the results, and calls the
model again until the turn finishes:

```elixir
{:ok, session} =
  Pea.start_session(
    tools: [
      {Pea.Tool.Read, max_bytes: 200_000},
      Pea.Tool.Write,
      Pea.Tool.Edit,
      Pea.Tool.Bash
    ],
    root: File.cwd!(),
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

:ok = Pea.send(session, "How many lines are in mix.exs?")
```

While `Pea.Tool.Bash` runs a foreground command, subscribers receive
`{:tool_output, tool_call_id, chunk}` events. See
[How to write a tool](how-to-write-a-tool.md) to build custom tools and
[How to run a background task](how-to-run-a-background-task.md) to let the
model start background commands.

## Persist and resume a session

Every log entry is written to `:storage` before it is broadcast to subscribers.
On startup, a session loads any existing entries for its `:session_id` and
resumes from where it left off:

```elixir
model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")

{:ok, session} = Pea.start_session(session_id: "s1", model: model)
:ok = Pea.send(session, "My name is Ada. Reply with just: noted")

# Later, after the turn finishes:
:ok = Pea.stop_session(session)

{:ok, session} = Pea.start_session(session_id: "s1", model: model)
:ok = Pea.send(session, "What is my name? One word.")
```

Session options (`:model`, `:system`, `:tools`, `:compactor`, `:retry`) are not
stored in the log, so pass them whenever you start or resume the session.

When `:storage` is omitted, the session uses `Pea.Storage.default/0`, which
keeps entries in ETS for `Pea.Config.default_storage_ttl/0`. To persist sessions
to disk or a database, pass a `t:Pea.Storage.t/0` adapter pair such as
`Pea.Storage.Jsonl`:

```elixir
# In your supervision tree:
# {Pea.Storage.Jsonl, name: MyApp.Files, dir: "priv/sessions"}

{:ok, session} =
  Pea.start_session(
    storage: {Pea.Storage.Jsonl, MyApp.Files},
    session_id: "s2",
    model: model
  )
```

See [How to write a storage adapter](how-to-write-a-storage-adapter.md) and
[How to buffer storage writes](how-to-buffer-storage-writes.md).

## Subscribe additional processes

Any process can subscribe to a session's events by session id, even before the
session has started:

```elixir
:ok = Pea.subscribe("s1")
```

Subscribers receive all events emitted after `Pea.subscribe/1` returns. Past
events are not replayed; read the stored log with `Pea.Storage.read_session/2`
to catch up on prior history. Call `Pea.unsubscribe/1` to stop receiving events,
or pass `subscribe: false` to `Pea.start_session/1` when the starter process
does not need events.

## Supervise sessions in your application

`Pea.start_session/1` starts sessions under Pea's internal supervisor. To place
sessions under your own supervision tree instead, start a `DynamicSupervisor` in
your application and add `Pea.Runtime.SessionSupervisor` children to it:

```elixir
children = [
  {DynamicSupervisor, name: MyApp.Sessions, strategy: :one_for_one}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
```

In your listener process, call `Pea.subscribe/1` *before* starting the
`Pea.Runtime.SessionSupervisor` child so you do not miss any initial events
(such as `:resume` activity):

```elixir
defmodule MyApp.Listener do
  use GenServer

  def start_link({session_id, model}) do
    GenServer.start_link(__MODULE__, {session_id, model})
  end

  @impl true
  def init({session_id, model}) do
    :ok = Pea.subscribe(session_id)

    child = {Pea.Runtime.SessionSupervisor, session_id: session_id, model: model}

    case DynamicSupervisor.start_child(MyApp.Sessions, child) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {:ok, session_id}
  end

  @impl true
  def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
    IO.write(delta)
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
end

model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
{:ok, _listener} = MyApp.Listener.start_link({"s3", model})
:ok = Pea.send("s3", "What is a fold?")
```

Each session registers under its `:session_id` regardless of which supervisor
started it, so `Pea.send/2`, `Pea.interrupt/2`, `Pea.status/1`, `Pea.whereis/1`,
and `Pea.stop_session/1` work identically.

## Handle turn errors

When a turn fails with an unrecoverable error (or after exhausting retries), the
session records a `Pea.Session.Entry.Error` in the log, emits
`{:turn_end, {:error, error}}`, and returns to `:idle`. Match that clause before
your general `:turn_end` clause:

```elixir
def handle_info({:pea_session, _session, {:turn_end, {:error, %Pea.Error{} = error}}}, session) do
  IO.puts("turn failed (#{error.type} #{error.status}): #{error.message}")
  {:noreply, session}
end
```

Transient errors such as rate limits, overloads, 5xx responses, and dropped
connections are retried automatically before failing the turn; see
[How to configure retries](how-to-configure-retries.md).

## Stop a session

Call `Pea.stop_session/1` to terminate the session and any in-flight generation
or background tasks:

```elixir
:ok = Pea.stop_session(session)
```

To abort only the current turn while keeping the session alive, call
`Pea.interrupt/2` instead; see
[How to steer a running session](how-to-steer-a-running-session.md).
