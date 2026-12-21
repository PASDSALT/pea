defmodule Pea.Storage.Memory do
  @moduledoc """
  Implements `Pea.Storage` in one ETS table.

  `new/1` creates a `:public` `:ordered_set` owned by the calling process. Rows
  are keyed `{session_id, seq}`. Every operation is an ETS call made by the
  calling process. The table dies with its owner.

  ## Examples

      iex> table = Pea.Storage.Memory.new()
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Storage.Memory.append(table, [entry])
      :ok
      iex> Pea.Storage.Memory.read_session(table, "s1") == {:ok, [entry]}
      true

  As a session's storage:

      storage = {Pea.Storage.Memory, Pea.Storage.Memory.new()}

      {:ok, session} =
        Pea.start_session(
          storage: storage,
          model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
        )
  """

  @behaviour Pea.Storage

  alias Pea.Session.Entry
  alias Pea.Storage

  @typedoc "The ETS table holding the entries."
  @type t :: :ets.table()

  @doc """
  Creates the table and returns it, owned by the calling process.

  `opts` follow `:ordered_set`, `:public`, `read_concurrency: true` and
  `write_concurrency: true` in the `:ets.new/2` options.

  ## Examples

      iex> table = Pea.Storage.Memory.new()
      iex> :ets.info(table, :type)
      :ordered_set
  """
  @spec new([:ets.table_type() | tuple() | atom()]) :: t()
  def new(opts \\ []), do: new(:pea_session_entries, opts)

  @doc """
  Creates the table under `name` and returns it.

  With `:named_table` in `opts` the table is registered under `name` and the
  return value is `name`. `Pea.Storage.Buffer` creates its tables this way.

  ## Examples

      iex> table = Pea.Storage.Memory.new(:pea_memory_doctest, [:named_table])
      iex> :ets.info(table, :named_table)
      true
  """
  @spec new(atom(), [:ets.table_type() | tuple() | atom()]) :: t()
  def new(name, opts) when is_atom(name) and is_list(opts) do
    # :ordered_set for the range scan; :public because callers write from their
    # own processes rather than through an owner. write_concurrency on an
    # ordered_set buys per-range locks rather than per-row ones, which is the
    # right trade here: appends to different sessions are in different ranges.
    :ets.new(
      name,
      [:ordered_set, :public, read_concurrency: true, write_concurrency: true] ++ opts
    )
  end

  @doc """
  Stores every entry with one `:ets.insert_new/2`, or stores nothing.

  Returns `{:error, {:seq_taken, {session_id, seq}}}` when a key repeats within
  `entries` or is already stored.
  """
  @impl Storage
  @spec append(t(), [Entry.t()]) :: :ok | {:error, Storage.error()}
  def append(table, entries) do
    # `Pea.Storage.no_duplicates_within/1` first because `:ets.insert_new/2` reports
    # only on what the table already held: the same key twice in one call returns
    # true and stores one row, losing an entry silently.
    with :ok <- Storage.no_duplicates_within(entries) do
      rows = Enum.map(entries, &{{&1.session_id, &1.seq}, &1})

      if :ets.insert_new(table, rows) do
        :ok
      else
        {:error, already_stored(table, rows)}
      end
    end
  end

  # `:ets.insert_new/2` returns a bare `false`, so probe `rows` for the first
  # colliding key. If a concurrent delete removed it before this check, fall
  # back to `first_key`.
  defp already_stored(table, rows) do
    {first_key, _entry} = hd(rows)

    key =
      Enum.find_value(rows, first_key, fn {key, _entry} ->
        if :ets.member(table, key), do: key
      end)

    {:seq_taken, key}
  end

  @doc """
  Returns every entry stored under `session_id`, in `seq` order.

  Returns `{:error, {:unknown_session, session_id}}` when none is stored.
  """
  @impl Storage
  @spec read_session(t(), Storage.session_id()) ::
          {:ok, [Entry.t()]} | {:error, Storage.error()}
  def read_session(table, session_id) do
    # The first key element is bound, so this scans only this session's range.
    case :ets.select(table, [{{{session_id, :_}, :"$1"}, [], [:"$1"]}]) do
      [] -> {:error, {:unknown_session, session_id}}
      entries -> {:ok, entries}
    end
  end

  @doc """
  Returns the ids of every session with entries stored.

  Reads one key per session.
  """
  @impl Storage
  @spec list_sessions(t()) :: {:ok, [Storage.session_id()]}
  def list_sessions(table) do
    {:ok, walk_sessions(table, :ets.first(table), [])}
  end

  defp walk_sessions(_table, :"$end_of_table", acc), do: Enum.reverse(acc)

  defp walk_sessions(table, {session_id, _rest}, acc) do
    walk_sessions(table, :ets.next(table, past(session_id)), [session_id | acc])
  end

  # Sentinel key that sorts after every `{session_id, seq}` row for `session_id`
  # and before the next session's first key. `session_id <> <<0>>` is the
  # smallest binary greater than `session_id`, and `-1` sorts below any
  # non-negative `seq` if a session is literally named `session_id <> <<0>>`.
  defp past(session_id), do: {session_id <> <<0>>, -1}

  @doc """
  Removes every entry stored under `session_id`.

  Returns `{:error, {:unknown_session, session_id}}` when none was stored.
  """
  @impl Storage
  @spec delete_session(t(), Storage.session_id()) :: :ok | {:error, Storage.error()}
  def delete_session(table, session_id) do
    case :ets.select_delete(table, [{{{session_id, :_}, :_}, [], [true]}]) do
      0 -> {:error, {:unknown_session, session_id}}
      _deleted -> :ok
    end
  end
end
