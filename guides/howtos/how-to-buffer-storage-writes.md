# How to buffer storage writes

This guide shows how to place `Pea.Storage.Buffer` in front of a `Pea.Storage`
adapter so sessions append entries to ETS immediately and flush them to your
backend in batches. You need a storage adapter such as `Pea.Storage.Jsonl` or a
custom implementation; see
[How to write a storage adapter](how-to-write-a-storage-adapter.md).

## Start the buffer in your supervision tree

In `lib/my_app/application.ex`, add `Pea.Storage.Buffer` to your supervision
tree *after* the backend it writes to. Pass the backend as a `{module, store}`
tuple under `:storage`:

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Pea.Storage.Jsonl, name: MyApp.Files, dir: "priv/sessions"},
      {Pea.Storage.Buffer,
       name: MyApp.Log,
       storage: {Pea.Storage.Jsonl, MyApp.Files},
       flush: [every: 200, or_after: 50],
       ttl: :timer.hours(1)}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end
end
```

Supervision order matters at both startup and shutdown:

- Starting the backend first ensures it is ready before the buffer's first
  flush runs.
- Stopping the backend last (because supervisors shut children down in reverse
  start order) ensures the backend is still alive when a stopping buffer performs
  its final flush.

If your adapter writes to an Ecto repository, place the repo before the buffer:

```elixir
children = [
  MyApp.Repo,
  {Pea.Storage.Buffer, name: MyApp.Log, storage: {MyApp.Storage.SQL, MyApp.Repo}}
]
```

## Point sessions at the buffer

`Pea.Storage.Buffer` implements `Pea.Storage`, using its `:name` as the store
term. Pass `{Pea.Storage.Buffer, MyApp.Log}` as `:storage` when starting a
session:

```elixir
{:ok, session} =
  Pea.start_session(
    storage: {Pea.Storage.Buffer, MyApp.Log},
    session_id: "s1",
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

:ok = Pea.send(session, "My name is Ada. Reply with just: noted")
```

New entries land in ETS immediately and can be read before the next batch
flushes to the backend:

```elixir
{:ok, entries} = Pea.Storage.read_session({Pea.Storage.Buffer, MyApp.Log}, "s1")
```

## Tune flush triggers

Configure `:flush` with `:every` (pending entry count) and `:or_after`
(milliseconds). The buffer flushes whenever either threshold is reached first:

```elixir
# Busy node: larger batches across concurrent sessions
flush: [every: 500, or_after: 100]

# Quiet node: smaller batches, flushed shortly after a turn finishes
flush: [every: 20, or_after: 1_000]
```

Raise `:every` for fewer, larger writes to your database. Lower `:or_after` to
shrink the window of entries that could be lost if the BEAM node crashes before
a flush.

If losing an entry on a node crash is unacceptable, set `flush: :sync` to write
through to the backend on the calling process before `Pea.Storage.append/2`
returns while still serving reads from ETS:

```elixir
{Pea.Storage.Buffer,
 name: MyApp.Log,
 storage: {MyApp.Storage.SQL, MyApp.Repo},
 flush: :sync}
```

## Flush manually

 A stopping buffer flushes automatically during shutdown. To force a synchronous
checkpoint at any other time, call `Pea.Storage.Buffer.flush/1`:

```elixir
:ok = Pea.Storage.Buffer.flush(MyApp.Log)
```

If the backend fails, `Pea.Storage.Buffer.flush/1` returns the error and leaves
the pending entries queued for the next flush attempt:

```elixir
{:error, {:storage_failure, reason}} = Pea.Storage.Buffer.flush(MyApp.Log)
```

## Set the ETS eviction window

Pass `:ttl` in milliseconds to control how long an inactive session's entries
remain cached in ETS after its last append or read:

```elixir
ttl: :timer.minutes(10)
```

The sweeper never evicts a session that has unflushed entries or a live session
process. When a backed buffer evicts a session, only the ETS copy is removed;
the next `Pea.Storage.read_session/2` reloads it from the backend. Pass
`ttl: :infinity` to keep entries in ETS until `Pea.Storage.delete_session/2` is
called.

Refer to `Pea.Storage.Buffer` for the full list of options and defaults.

## Monitor flush backlog with Telemetry

Attach a handler to `[:pea, :storage, :flush, :stop]` and monitor `:pending`. A
`:pending` count that grows across flushes indicates that the backend cannot
keep up with write volume:

```elixir
:telemetry.attach(
  "log-flush",
  [:pea, :storage, :flush, :stop],
  fn _event, %{written: written, pending: pending}, %{result: result}, _config ->
    Logger.info("flushed #{written} entries, #{pending} queued, #{inspect(result)}")
  end,
  nil
)
```

See `Pea.Runtime.Telemetry` for all storage events and measurements.
