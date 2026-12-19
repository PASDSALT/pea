defmodule Pea.Storage do
  @moduledoc """
  Behaviour and dispatch functions for storing session entries.

  A storage handle is a `{module, store}` tuple where `module` implements
  `Pea.Storage` and `store` is the adapter's state or process reference.

      storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}
      entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))

      :ok = Pea.Storage.append(storage, [entry])
      {:ok, [^entry]} = Pea.Storage.read_session(storage, "s1")
      {:ok, ["s1"]} = Pea.Storage.list_sessions(storage)

  ## Callbacks

  An adapter implements `c:append/2`, `c:read_session/2`, `c:list_sessions/1`,
  and `c:delete_session/2`. A store may be called from multiple processes
  concurrently. `Pea.Storage.ConformanceTest` tests the behaviour contract.

  ## Guarantees

    * `append/2` stores all of its entries or none of them.
    * Entries are keyed on `{session_id, seq}`. Appending an already-stored key
      returns `{:error, {:seq_taken, {session_id, seq}}}` without overwriting.
    * `read_session/2` returns entries in `seq` order.
    * `read_session/2` and `delete_session/2` return
      `{:error, {:unknown_session, id}}` when a session has no entries.
    * A concurrent `read_session/2` may observe a partially written batch.

  ## Default

  When a session starts without `:storage`, it uses `default/0`: an ETS-backed
  `Pea.Storage.Buffer` started by Pea's application supervisor with no backend.
  Entries expire after `Pea.Config.default_storage_ttl/0`.

  See [How to write a storage adapter](how-to-write-a-storage-adapter.md).
  """

  alias Pea.Session.Entry

  @typedoc """
  Adapter state or identifier, such as an ETS table, Ecto repo, or directory path.
  """
  @type store :: term()

  @typedoc "An adapter module and its store."
  @type t :: {module(), store()}

  @typedoc "Opaque string identifier for a session."
  @type session_id :: String.t()

  @typedoc """
  Storage error reason.

    * `{:seq_taken, {session_id, seq}}` - an entry with this `seq` is already
      stored in this session.
    * `{:unknown_session, id}` - no entries are stored under this session.
    * `{:storage_failure, term}` - an underlying storage failure with the
      driver's reason.
  """
  @type error ::
          {:seq_taken, {session_id(), Entry.seq()}}
          | {:unknown_session, session_id()}
          | {:storage_failure, term()}

  @doc """
  Stores every entry in `entries`, or none of them.

  Entries are filed under their own `session_id`, so one call may span
  sessions. Returns `{:error, {:seq_taken, {session_id, seq}}}` if any entry's
  `seq` is already stored under the same session or appears twice in `entries`.
  Returns `:ok` for `[]`.
  """
  @callback append(store(), [Entry.t()]) :: :ok | {:error, error()}

  @doc """
  Returns every entry stored under `session_id`, in `seq` order.

  Returns `{:error, {:unknown_session, session_id}}` if no entry is stored
  under `session_id`.
  """
  @callback read_session(store(), session_id()) :: {:ok, [Entry.t()]} | {:error, error()}

  @doc """
  Returns the ids of every session with at least one stored entry.

  Order is unspecified.
  """
  @callback list_sessions(store()) :: {:ok, [session_id()]} | {:error, error()}

  @doc """
  Removes every entry stored under `session_id`.

  Returns `{:error, {:unknown_session, session_id}}` if no entry is stored
  under `session_id`.
  """
  @callback delete_session(store(), session_id()) :: :ok | {:error, error()}

  @doc """
  Returns the default storage used when a session is started without `:storage`.

  A `Pea.Storage.Buffer` with no backend, started by Pea's application
  supervisor. Entries survive a session crash and expire
  `Pea.Config.default_storage_ttl/0` after the last append or read.

  ## Examples

      iex> Pea.Storage.default()
      {Pea.Storage.Buffer, Pea.Storage.Default}
  """
  @spec default() :: t()
  def default, do: {Pea.Storage.Buffer, Pea.Storage.Default}

  @doc """
  Stores `entries`, a single entry or a list, in `storage`.

  See `c:append/2`.

  ## Examples

      iex> storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Storage.append(storage, entry)
      :ok
      iex> Pea.Storage.append(storage, entry)
      {:error, {:seq_taken, {"s1", 0}}}
  """
  @spec append(t(), Entry.t() | [Entry.t()]) :: :ok | {:error, error()}
  def append({module, store}, entries), do: module.append(store, List.wrap(entries))

  @doc """
  Returns every entry stored under `session_id`, in `seq` order.

  See `c:read_session/2`.

  ## Examples

      iex> storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Storage.append(storage, entry)
      :ok
      iex> Pea.Storage.read_session(storage, "s1") == {:ok, [entry]}
      true
      iex> Pea.Storage.read_session(storage, "nope")
      {:error, {:unknown_session, "nope"}}
  """
  @spec read_session(t(), session_id()) :: {:ok, [Entry.t()]} | {:error, error()}
  def read_session({module, store}, session_id), do: module.read_session(store, session_id)

  @doc """
  Returns the ids of every session with stored entries.

  See `c:list_sessions/1`.

  ## Examples

      iex> storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}
      iex> Pea.Storage.list_sessions(storage)
      {:ok, []}
      iex> Pea.Storage.append(
      ...>   storage,
      ...>   Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      ...> )
      :ok
      iex> Pea.Storage.list_sessions(storage)
      {:ok, ["s1"]}
  """
  @spec list_sessions(t()) :: {:ok, [session_id()]} | {:error, error()}
  def list_sessions({module, store}), do: module.list_sessions(store)

  @doc """
  Removes every entry stored under `session_id`.

  See `c:delete_session/2`.

  ## Examples

      iex> storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Storage.append(storage, entry)
      :ok
      iex> Pea.Storage.delete_session(storage, "s1")
      :ok
      iex> Pea.Storage.delete_session(storage, "s1")
      {:error, {:unknown_session, "s1"}}
  """
  @spec delete_session(t(), session_id()) :: :ok | {:error, error()}
  def delete_session({module, store}, session_id), do: module.delete_session(store, session_id)

  @doc """
  Checks that no `{session_id, seq}` key appears more than once in `entries`.

  Returns `:ok`, or `{:error, {:seq_taken, {session_id, seq}}}` for the first
  duplicate key. Useful in `c:append/2` before batch insertion when the backing
  store (such as `:ets.insert_new/2` or `ON CONFLICT DO NOTHING`) does not
  reject duplicates within a single batch.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Storage.no_duplicates_within([entry])
      :ok
      iex> Pea.Storage.no_duplicates_within([entry, entry])
      {:error, {:seq_taken, {"s1", 0}}}
  """
  @spec no_duplicates_within([Entry.t()]) :: :ok | {:error, error()}
  def no_duplicates_within(entries) do
    entries
    |> Enum.reduce_while(MapSet.new(), fn entry, seen ->
      key = {entry.session_id, entry.seq}

      if MapSet.member?(seen, key) do
        {:halt, {:error, {:seq_taken, key}}}
      else
        {:cont, MapSet.put(seen, key)}
      end
    end)
    |> case do
      %MapSet{} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
