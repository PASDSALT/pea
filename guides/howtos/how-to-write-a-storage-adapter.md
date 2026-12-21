# How to write a storage adapter

This guide shows how to implement the `Pea.Storage` behaviour for a custom
persistence backend and verify it with `Pea.Storage.ConformanceTest`. To batch
writes in front of your adapter, see
[How to buffer storage writes](how-to-buffer-storage-writes.md).

## Implement the Pea.Storage callbacks

A storage adapter is a module that implements `Pea.Storage` paired with a
`t:Pea.Storage.store/0` handle (such as a repo module, process name, or table
id) as `{module, store}`. Implement `c:Pea.Storage.append/2`,
`c:Pea.Storage.read_session/2`, `c:Pea.Storage.list_sessions/1`, and
`c:Pea.Storage.delete_session/2`:

```elixir
defmodule MyApp.Storage.Agent do
  @behaviour Pea.Storage

  def new do
    {:ok, pid} = Agent.start_link(fn -> %{} end)
    pid
  end

  @impl Pea.Storage
  def append(pid, entries) do
    with :ok <- Pea.Storage.no_duplicates_within(entries) do
      Agent.get_and_update(pid, fn sessions ->
        case place_all(sessions, entries) do
          {:ok, placed} -> {:ok, placed}
          {:error, _reason} = error -> {error, sessions}
        end
      end)
    end
  end

  @impl Pea.Storage
  def read_session(pid, session_id) do
    case Agent.get(pid, &Map.fetch(&1, session_id)) do
      {:ok, by_seq} -> {:ok, by_seq |> Enum.sort() |> Enum.map(&elem(&1, 1))}
      :error -> {:error, {:unknown_session, session_id}}
    end
  end

  @impl Pea.Storage
  def list_sessions(pid) do
    {:ok, Agent.get(pid, &Map.keys/1)}
  end

  @impl Pea.Storage
  def delete_session(pid, session_id) do
    Agent.get_and_update(pid, fn sessions ->
      case Map.pop(sessions, session_id) do
        {nil, sessions} -> {{:error, {:unknown_session, session_id}}, sessions}
        {_entries, remaining} -> {:ok, remaining}
      end
    end)
  end

  defp place_all(sessions, entries) do
    Enum.reduce_while(entries, {:ok, sessions}, fn entry, {:ok, sessions} ->
      by_seq = Map.get(sessions, entry.session_id, %{})

      if Map.has_key?(by_seq, entry.seq) do
        {:halt, {:error, {:seq_taken, {entry.session_id, entry.seq}}}}
      else
        updated = Map.put(by_seq, entry.seq, entry)
        {:cont, {:ok, Map.put(sessions, entry.session_id, updated)}}
      end
    end)
  end
end
```

Your implementation must satisfy these contract requirements:

- **All-or-nothing appends keyed on `{session_id, seq}`** — If any entry in
  `entries` collides with an already-stored `{session_id, seq}` or repeats a key
  within the same batch, `c:Pea.Storage.append/2` must store *none* of the
  entries and return `{:error, {:seq_taken, {session_id, seq}}}`. Call
  `Pea.Storage.no_duplicates_within/1` at the start of `c:Pea.Storage.append/2`
  (primitives like `:ets.insert_new/2` and SQL `ON CONFLICT DO NOTHING` do not
  reject duplicate keys within a single batch).
- **Empty and multi-session appends** — Appending `[]` returns `:ok` and creates
  no session. A single `c:Pea.Storage.append/2` call may contain entries for
  multiple `session_id`s; file each entry under its own `entry.session_id`.
- **Sequence ordering** — `c:Pea.Storage.read_session/2` must return entries
  sorted by `seq` ascending.
- **Unknown sessions** — Both `c:Pea.Storage.read_session/2` and
  `c:Pea.Storage.delete_session/2` must return
  `{:error, {:unknown_session, session_id}}` when no entries exist for
  `session_id` (never `{:ok, []}`).
- **Concurrency** — Multiple processes may call the same `store` concurrently.
- **Backend failures** — Wrap driver or I/O errors in
  `{:error, {:storage_failure, reason}}`.

Refer to `Pea.Storage` for the complete callback and type specifications.

## Verify the adapter with ConformanceTest

Add `use Pea.Storage.ConformanceTest` to an ExUnit test module, passing a
zero-arity `:storage` function that returns a fresh `{module, store}` pair for
each test:

```elixir
defmodule MyApp.Storage.AgentTest do
  use ExUnit.Case, async: true

  use Pea.Storage.ConformanceTest,
    storage: fn -> {MyApp.Storage.Agent, MyApp.Storage.Agent.new()} end
end
```

If your store requires cleanup after each test, register it inside the
`:storage` function with `ExUnit.Callbacks.on_exit/1`.

## Use the adapter with a session

Pass your `{module, store}` tuple as `:storage` to `Pea.start_session/1` (or to
`Pea.Storage.Buffer` for batched writes) and read entries back with
`Pea.Storage.read_session/2`:

```elixir
storage = {MyApp.Storage.Agent, MyApp.Storage.Agent.new()}

{:ok, session} =
  Pea.start_session(
    storage: storage,
    session_id: "s1",
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

{:ok, entries} = Pea.Storage.read_session(storage, "s1")
```
