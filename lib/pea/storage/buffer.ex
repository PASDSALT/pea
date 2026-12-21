defmodule Pea.Storage.Buffer do
  @moduledoc """
  Buffers session entries in ETS and flushes them in batches to a backing
  `Pea.Storage` adapter.

  A buffer is a `Pea.Storage` adapter whose store term is its `:name`. Sessions
  append directly to ETS. A writer process flushes pending entries to the
  backend in batches, and a periodic sweep evicts sessions untouched for `:ttl`.

      children = [
        {Pea.Storage.Jsonl, name: MyApp.Files, dir: "priv/sessions"},
        {Pea.Storage.Buffer,
         name: MyApp.Log,
         storage: {Pea.Storage.Jsonl, MyApp.Files},
         flush: [every: 200, or_after: 50]}
      ]

      {:ok, session} =
        Pea.start_session(
          storage: {Pea.Storage.Buffer, MyApp.Log},
          model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
        )

  Start a buffer after the backend it writes to. See
  [How to buffer storage writes](how-to-buffer-storage-writes.md).

  ## Options

    * `:name` - required. An atom used as the store term and as the writer's
      registered name.
    * `:storage` - a `t:Pea.Storage.t/0` backend to flush to. Defaults to `nil`,
      which keeps entries in ETS only.
    * `:flush` - `[every: entries, or_after: ms]`, or `:sync` to write to the
      backend synchronously on the calling process. Defaults to
      `[every: 100, or_after: 100]`. Requires `:storage`.
    * `:ttl` - milliseconds a session's rows remain in ETS after the last append
      or read, or `:infinity`. Defaults to `Pea.Config.default_storage_ttl/0`.

  ## Tables

  Three named public ETS tables owned by a dedicated table-holder process:

    * `<name>.Entries` - `:ordered_set` holding `{session_id, seq}` entry rows,
      managed via `Pea.Storage.Memory`.
    * `<name>.Pending` - `:ordered_set` of `{session_id, seq}` keys not yet
      flushed to `:storage`.
    * `<name>.Touched` - `:set` mapping each `session_id` to its last access
      time in monotonic milliseconds.

  ## Flush

  Each flush drains `<name>.Pending` in chunks of `:every` entries and appends
  each chunk to `:storage` via `Pea.Storage.append/2`. Flushed keys are removed
  from `<name>.Pending`. If the backend returns
  `{:error, {:seq_taken, {session_id, seq}}}`, the key is treated as flushed
  when the backend's stored entry equals the buffered entry, and returned as an
  error otherwise. A `{:storage_failure, term}` leaves the remaining keys in
  `<name>.Pending` for the next flush. Call `flush/1` to flush synchronously:

      :ok = Pea.Storage.Buffer.flush(MyApp.Log)

  ## Eviction

  The sweeper runs every tenth of `:ttl`. Sessions with pending keys or a live
  session process are skipped. When `:storage` is configured, evicting a session
  removes its ETS rows, and a later `read_session/2` reloads them from the
  backend.

  ## Telemetry

  Emits `[:pea, :storage, :flush, :stop]` and `[:pea, :storage, :sweep, :stop]`.
  See `Pea.Runtime.Telemetry` for measurements and metadata.
  """

  use Supervisor

  alias Pea.Config
  alias Pea.Session.Entry
  alias Pea.Storage
  alias Pea.Storage.Buffer.Lock
  alias Pea.Storage.Buffer.Tables
  alias Pea.Storage.Buffer.Writer
  alias Pea.Storage.Memory

  @behaviour Pea.Storage

  @known [:name, :storage, :flush, :ttl]
  @every 100
  @or_after 100
  @flush_timeout 30_000

  @typedoc "A buffer's registered name, and the store term sessions pass."
  @type name :: atom()

  @typedoc "The buffer's configuration."
  @type config :: %{
          name: name(),
          tables: atom(),
          entries: atom(),
          pending: atom(),
          touched: atom(),
          complete: atom(),
          storage: Storage.t() | nil,
          flush: :sync | {pos_integer(), pos_integer()},
          ttl: pos_integer() | :infinity
        }

  @doc """
  Builds a supervisor child spec keyed by `:name`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  Starts a buffer's tables and its writer.

  Takes the options above. Raises `ArgumentError` on unknown keys or when
  `:flush` is given without `:storage`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    config = config(opts)

    Supervisor.start_link(__MODULE__, config, name: config.tables)
  end

  @impl Supervisor
  def init(config) do
    Supervisor.init([{Tables, config}, {Writer, config}], strategy: :rest_for_one)
  end

  @doc """
  Flushes all pending entries to the backend synchronously.

  Returns `:ok` immediately when `:storage` is `nil`.

  ## Examples

      Pea.Storage.Buffer.flush(MyApp.Log)
      #=> :ok
  """
  @spec flush(name()) :: :ok | {:error, Storage.error()}
  def flush(name) when is_atom(name) do
    GenServer.call(name, :flush, @flush_timeout)
  end

  @doc """
  Stores `entries` in ETS and queues them for the backend.

  With `flush: :sync`, appends to the backend first on the calling process.
  """
  @impl Storage
  @spec append(name(), [Entry.t()]) :: :ok | {:error, Storage.error()}
  def append(name, entries) do
    config = config(name)

    Lock.sessions(config, Enum.map(entries, & &1.session_id), fn ->
      buffer(config, entries)
    end)
  end

  @doc """
  Returns every entry stored under `session_id`, in `seq` order.

  If `session_id` is not in ETS and `:storage` is configured, reads from the
  backend and caches the entries in ETS.
  """
  @impl Storage
  @spec read_session(name(), Storage.session_id()) ::
          {:ok, [Entry.t()]} | {:error, Storage.error()}
  def read_session(name, session_id) do
    config = config(name)

    Lock.sessions(config, [session_id], fn ->
      if config.storage == nil or :ets.member(config.complete, session_id) do
        cached(config, session_id)
      else
        fill(config, session_id)
      end
    end)
  end

  @doc """
  Returns the ids of every session in ETS or in the backend.
  """
  @impl Storage
  @spec list_sessions(name()) :: {:ok, [Storage.session_id()]} | {:error, Storage.error()}
  def list_sessions(name) do
    config = config(name)
    {:ok, buffered} = Memory.list_sessions(config.entries)

    with {:ok, stored} <- backend_sessions(config) do
      {:ok, Enum.uniq(buffered ++ stored)}
    end
  end

  @doc """
  Removes every entry stored under `session_id`, from ETS and from the backend.

  Runs on the writer, after any flush in flight.
  """
  @impl Storage
  @spec delete_session(name(), Storage.session_id()) :: :ok | {:error, Storage.error()}
  def delete_session(name, session_id) when is_atom(name) do
    GenServer.call(name, {:delete_session, session_id}, @flush_timeout)
  end

  defp buffer(%{storage: nil} = config, entries) do
    with :ok <- Memory.append(config.entries, entries) do
      touched(config, entries)
    end
  end

  defp buffer(%{flush: :sync} = config, entries) do
    with :ok <- Storage.append(config.storage, entries),
         :ok <- Memory.append(config.entries, entries) do
      touched(config, entries)
    end
  end

  defp buffer(%{flush: {every, _or_after}} = config, entries) do
    with :ok <- Memory.append(config.entries, entries) do
      :ets.insert(config.pending, Enum.map(entries, &{{&1.session_id, &1.seq}, true}))

      touched(config, entries)

      if :ets.info(config.pending, :size) >= every, do: GenServer.cast(config.name, :flush)

      :ok
    end
  end

  defp cached(config, session_id) do
    case Memory.read_session(config.entries, session_id) do
      {:ok, entries} -> {:ok, touch(config, entries)}
      error -> error
    end
  end

  defp fill(config, session_id) do
    case Storage.read_session(config.storage, session_id) do
      {:ok, entries} ->
        # Keep buffered payloads on collisions, including unflushed conflicts.
        Enum.each(entries, fn entry ->
          :ets.insert_new(config.entries, {{entry.session_id, entry.seq}, entry})
        end)

        :ets.insert(config.complete, {session_id})
        cached(config, session_id)

      {:error, {:unknown_session, ^session_id}} ->
        case cached(config, session_id) do
          {:ok, _entries} = result ->
            :ets.insert(config.complete, {session_id})
            result

          error ->
            error
        end

      error ->
        error
    end
  end

  defp backend_sessions(%{storage: nil} = _config), do: {:ok, []}

  defp backend_sessions(config), do: Storage.list_sessions(config.storage)

  defp touched(config, records) do
    _ = touch(config, records)

    :ok
  end

  defp touch(config, records) do
    now = System.monotonic_time(:millisecond)

    records
    |> Enum.uniq_by(& &1.session_id)
    |> Enum.each(&:ets.insert(config.touched, {&1.session_id, now}))

    records
  end

  defp config(name) when is_atom(name), do: :persistent_term.get({__MODULE__, name})

  defp config(opts) when is_list(opts) do
    known!(opts)
    name = Keyword.fetch!(opts, :name)
    storage = Keyword.get(opts, :storage)

    %{
      name: name,
      tables: :"#{name}.Tables",
      entries: :"#{name}.Entries",
      pending: :"#{name}.Pending",
      touched: :"#{name}.Touched",
      complete: :"#{name}.Complete",
      storage: storage,
      flush: flush(storage, Keyword.get(opts, :flush)),
      ttl: ttl(Keyword.get(opts, :ttl))
    }
  end

  defp known!(opts) do
    case Keyword.keys(opts) -- @known do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{inspect(unknown)} are not a buffer's options, " <>
                "which are #{inspect(@known)}"
    end
  end

  defp flush(nil, nil), do: :sync

  defp flush(nil, flush) do
    raise ArgumentError,
          ":flush takes a :storage to write to. Got flush: #{inspect(flush)} with no :storage"
  end

  defp flush(_storage, nil), do: {@every, @or_after}
  defp flush(_storage, :sync), do: :sync

  defp flush(_storage, opts) when is_list(opts) do
    batch(Keyword.fetch!(opts, :every), Keyword.fetch!(opts, :or_after))
  end

  defp batch(every, or_after)
       when is_integer(every) and every > 0 and is_integer(or_after) and or_after > 0 do
    {every, or_after}
  end

  defp ttl(nil), do: Config.default_storage_ttl()
  defp ttl(:infinity), do: :infinity
  defp ttl(ms) when is_integer(ms) and ms > 0, do: ms
end
