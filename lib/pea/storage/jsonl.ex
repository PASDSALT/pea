defmodule Pea.Storage.Jsonl do
  @moduledoc """
  Stores each session's entries as a JSONL file.

  A JSONL store is a `Pea.Storage` adapter whose store term is its `:name`. One
  process registered under that name owns the directory and runs every callback.

      children = [
        {Pea.Storage.Jsonl, name: MyApp.Log, dir: "priv/sessions"}
      ]

      {:ok, session} =
        Pea.start_session(
          storage: {Pea.Storage.Jsonl, MyApp.Log},
          session_id: "s1",
          model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
        )

  Behind a `Pea.Storage.Buffer`, sessions append to ETS and the buffer's writer
  appends here in batches. See
  [How to buffer storage writes](how-to-buffer-storage-writes.md).

  ## Options

    * `:name` - required. An atom. The store term sessions pass, and the process's
      registered name.
    * `:dir` - required. An existing directory.
    * `:sync` - `true` calls `:file.sync/1` after each write. Defaults to `false`.

  ## Layout

  One file per session, `<dir>/<session id>.jsonl`, one entry per line in append
  order, as `Pea.Session.Recorder.lines/1` writes it. `read_session/2` sorts the
  lines by `seq`.

      priv/sessions/
        s1.jsonl
        s2.jsonl

  Each `.jsonl` file can be read with `Pea.Session.Recorder.read/1`, `jq`, or
  `tail -f`.

      $ jq -r .type priv/sessions/s1.jsonl
      user_message
      assistant_message

  Bytes in a session id outside `A-Z`, `a-z`, `0-9`, `-`, and `_` are
  percent-encoded in the filename. `list_sessions/1` decodes them back. Any
  other file in the directory is ignored.

  ## Errors

  Filesystem errors return `{:error, {:storage_failure, posix}}`. A `.jsonl`
  file with undecodable lines returns
  `{:error, {:storage_failure, {:bad_lines, problems}}}`, where each element is
  a `t:Pea.Session.Recorder.problem/0`. `read_session/2` returns
  `{:error, {:unknown_session, session_id}}` when a session's file is absent or
  empty.

  ## Durability

  All entries for a session in one `append/2` call are written in a single
  append-mode write. When `:sync` is `false`, writes are buffered by the OS.
  """

  use GenServer

  alias Pea.Session.Entry
  alias Pea.Session.Recorder
  alias Pea.Storage

  @behaviour Pea.Storage

  @known [:name, :dir, :sync]
  @suffix ".jsonl"
  @timeout 30_000

  # Safe characters and uppercase percent-escapes emitted by `URI.encode/2`.
  @safe "(?:[A-Za-z0-9_-]|%[0-9A-F]{2})*"
  @filename ~r/\A#{@safe}\.jsonl\z/

  @typedoc "A store's registered name, and the store term sessions pass."
  @type name :: atom()

  @typedoc "The store's GenServer state."
  @type state :: %{
          name: name(),
          dir: Path.t(),
          sync: boolean(),
          seqs: %{Storage.session_id() => MapSet.t(Entry.seq())}
        }

  @doc """
  Builds a child spec keyed by `:name`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @doc """
  Starts the process that owns `:dir`.

  Takes the options above. Raises `ArgumentError` on any other key, on a `:dir`
  that is not a directory, and on a `:sync` that is not a boolean.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    config = config(opts)

    GenServer.start_link(__MODULE__, config, name: config.name)
  end

  @doc """
  Appends `entries` to their sessions' files, or none of them.

  Returns `{:error, {:seq_taken, {session_id, seq}}}` when a key repeats within
  `entries` or is already in its session's file.
  """
  @impl Storage
  @spec append(name(), [Entry.t()]) :: :ok | {:error, Storage.error()}
  def append(name, entries) when is_atom(name) and is_list(entries) do
    GenServer.call(name, {:append, entries}, @timeout)
  end

  @doc """
  Returns every entry in `session_id`'s file, in `seq` order.

  Returns `{:error, {:unknown_session, session_id}}` when the file is absent or
  empty.
  """
  @impl Storage
  @spec read_session(name(), Storage.session_id()) ::
          {:ok, [Entry.t()]} | {:error, Storage.error()}
  def read_session(name, session_id) when is_atom(name) do
    GenServer.call(name, {:read_session, session_id}, @timeout)
  end

  @doc """
  Returns the id of every session with a file in `:dir`.
  """
  @impl Storage
  @spec list_sessions(name()) :: {:ok, [Storage.session_id()]} | {:error, Storage.error()}
  def list_sessions(name) when is_atom(name) do
    GenServer.call(name, :list_sessions, @timeout)
  end

  @doc """
  Removes `session_id`'s file.

  Returns `{:error, {:unknown_session, session_id}}` when the file is absent.
  """
  @impl Storage
  @spec delete_session(name(), Storage.session_id()) :: :ok | {:error, Storage.error()}
  def delete_session(name, session_id) when is_atom(name) do
    GenServer.call(name, {:delete_session, session_id}, @timeout)
  end

  @impl GenServer
  def init(config) do
    with {:ok, stat} <- File.stat(config.dir),
         :yes <-
           :global.register_name({__MODULE__, node(), stat.major_device, stat.inode}, self()),
         :ok <- recover(config) do
      {:ok, Map.put(config, :seqs, %{})}
    else
      :no -> {:stop, {:storage_failure, :directory_owned}}
      {:error, reason} -> {:stop, {:storage_failure, reason}}
    end
  end

  @impl GenServer
  def handle_call(_request, _from, %{failed: reason} = state) do
    {:reply, {:error, {:storage_failure, reason}}, state}
  end

  def handle_call({:append, entries}, _from, state) do
    case store(state, entries) do
      {:ok, state} ->
        {:reply, :ok, state}

      {:fatal, reason} ->
        {:reply, {:error, {:storage_failure, reason}}, Map.put(state, :failed, reason)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:read_session, session_id}, _from, state) do
    {:reply, read(state, session_id), state}
  end

  def handle_call(:list_sessions, _from, state) do
    {:reply, sessions(state), state}
  end

  def handle_call({:delete_session, session_id}, _from, state) do
    {reply, state} = remove(state, session_id)

    {:reply, reply, state}
  end

  defp store(state, entries) do
    groups = Enum.group_by(entries, & &1.session_id)

    with :ok <- Storage.no_duplicates_within(entries),
         {:ok, state} <- load(state, Map.keys(groups)),
         :ok <- fresh(state, entries) do
      write_all(state, groups)
    end
  end

  # Lazily populate `state.seqs` from disk on first access per session.
  defp load(state, session_ids) do
    Enum.reduce_while(session_ids, {:ok, state}, fn session_id, {:ok, state} ->
      case Map.fetch(state.seqs, session_id) do
        {:ok, _seqs} -> {:cont, {:ok, state}}
        :error -> loaded(state, session_id)
      end
    end)
  end

  defp loaded(state, session_id) do
    case read_log(state, session_id) do
      {:ok, entries} -> {:cont, {:ok, remember(state, session_id, entries)}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp fresh(state, entries) do
    Enum.find_value(entries, :ok, fn %{session_id: session_id, seq: seq} ->
      if MapSet.member?(state.seqs[session_id], seq),
        do: {:error, {:seq_taken, {session_id, seq}}}
    end)
  end

  @journal ".pea-jsonl-undo"

  defp write_all(state, groups) when map_size(groups) == 0, do: {:ok, state}

  defp write_all(state, groups) do
    # Encode before publishing the journal: exceptions cannot leave partial writes.
    writes = Enum.map(groups, fn {id, entries} -> {path(state, id), Recorder.lines(entries)} end)

    with {:ok, originals} <- originals(writes),
         :ok <- prepare(state, originals),
         :ok <- each(writes, fn {path, lines} -> append_file(path, lines, state.sync) end) do
      commit(state, groups)
    else
      {:error, reason} -> abort(state, reason)
    end
  end

  defp commit(state, groups) do
    case clear_journal(state) do
      :ok -> {:ok, Enum.reduce(groups, state, fn {id, es}, s -> remember(s, id, es) end)}
      {:error, reason} -> {:fatal, {:commit_uncertain, reason}}
    end
  end

  defp abort(state, reason) do
    case recover(state) do
      :ok -> {:error, {:storage_failure, reason}}
      {:error, rollback} -> {:fatal, {:rollback_failed, reason, rollback}}
    end
  end

  defp originals(writes) do
    Enum.reduce_while(writes, {:ok, []}, fn {path, _}, {:ok, acc} ->
      case File.lstat(path) do
        {:ok, %{type: :regular, size: size}} ->
          {:cont, {:ok, [[Path.basename(path), size] | acc]}}

        {:error, :enoent} ->
          {:cont, {:ok, [[Path.basename(path), nil] | acc]}}

        {:ok, _} ->
          {:halt, {:error, :einval}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp prepare(state, originals) do
    payload = JSON.encode!(originals)
    journal = JSON.encode!(%{"version" => 1, "payload" => payload, "sha256" => digest(payload)})
    target = Path.join(state.dir, @journal)

    with :ok <-
           with_file(target <> ".tmp", [:write], &write_synced(&1, journal)),
         :ok <- File.rename(target <> ".tmp", target),
         :ok <- sync_dir(state) do
      :ok
    end
  end

  defp recover(state) do
    case File.read(Path.join(state.dir, @journal)) do
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}

      {:ok, bytes} ->
        recover_journal(state, bytes)
    end
  end

  defp recover_journal(state, bytes) do
    with {:ok, originals} <- decode_journal(bytes),
         :ok <- each(originals, fn [name, size] -> rollback(Path.join(state.dir, name), size) end),
         :ok <- sync_dir(state) do
      clear_journal(state)
    end
  end

  defp write_synced(file, bytes) do
    with :ok <- :file.write(file, bytes), do: :file.sync(file)
  end

  defp decode_journal(bytes) do
    with {:ok, %{"version" => 1, "payload" => payload, "sha256" => hash}} <- JSON.decode(bytes),
         true <- is_binary(payload) and digest(payload) == hash,
         {:ok, originals} when is_list(originals) <- JSON.decode(payload),
         true <-
           Enum.all?(originals, fn
             [name, size] when is_binary(name) ->
               Regex.match?(@filename, name) and
                 (is_nil(size) or (is_integer(size) and size >= 0))

             _ ->
               false
           end),
         names = Enum.map(originals, &hd/1),
         true <- length(names) == length(Enum.uniq(names)) do
      {:ok, originals}
    else
      _ -> {:error, :corrupt_journal}
    end
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes))

  defp rollback(path, nil) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp rollback(path, size) do
    with {:ok, %{type: :regular, size: current}} when current >= size <- File.lstat(path) do
      restore_length(path, current, size)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_rollback_target}
    end
  end

  defp restore_length(path, size, size), do: with_file(path, [:read], &:file.sync/1)

  defp restore_length(path, _current, size) do
    with_file(path, [:read, :write], &truncate_synced(&1, size))
  end

  defp truncate_synced(file, size) do
    with {:ok, ^size} <- :file.position(file, size),
         :ok <- :file.truncate(file),
         do: :file.sync(file)
  end

  defp clear_journal(state) do
    with :ok <- File.rm(Path.join(state.dir, @journal)), do: sync_dir(state)
  end

  defp sync_dir(state), do: with_file(state.dir, [:read, :directory], &:file.sync/1)

  defp append_file(path, lines, sync) do
    with_file(path, [:read, :append], &append_lines(&1, lines, sync))
  end

  defp append_lines(file, lines, sync) do
    with {:ok, size} <- :file.position(file, :eof),
         {:ok, separator} <- separator(file, size),
         :ok <- :file.write(file, [separator, lines]) do
      if sync, do: :file.sync(file), else: :ok
    end
  end

  defp separator(_file, 0), do: {:ok, ""}

  defp separator(file, size) do
    case :file.pread(file, size - 1, 1) do
      {:ok, "\n"} -> {:ok, ""}
      {:ok, _} -> {:ok, "\n"}
      {:error, reason} -> {:error, reason}
      :eof -> {:error, :unexpected_eof}
    end
  end

  defp with_file(path, modes, fun) do
    with {:ok, file} <- :file.open(path, [:raw, :binary | modes]) do
      try do
        result = fun.(file)
        closed = :file.close(file)
        if result == :ok, do: closed, else: result
      after
        :file.close(file)
      end
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp remember(state, session_id, entries) do
    seqs = MapSet.new(entries, & &1.seq)

    update_in(state, [:seqs, session_id], fn
      nil -> seqs
      known -> MapSet.union(known, seqs)
    end)
  end

  defp read(state, session_id) do
    case read_log(state, session_id) do
      {:ok, []} -> {:error, {:unknown_session, session_id}}
      {:ok, entries} -> {:ok, Enum.sort_by(entries, & &1.seq)}
      {:error, _reason} = error -> error
    end
  end

  defp read_log(state, session_id) do
    case Recorder.read(path(state, session_id)) do
      {:ok, entries} ->
        {:ok, entries}

      {:error, :enoent} ->
        {:ok, []}

      {:error, {problems, _entries}} when is_list(problems) ->
        {:error, {:storage_failure, {:bad_lines, problems}}}

      {:error, posix} ->
        {:error, {:storage_failure, posix}}
    end
  end

  defp sessions(state) do
    case File.ls(state.dir) do
      {:ok, names} ->
        {:ok,
         names |> Enum.filter(&Regex.match?(@filename, &1)) |> Enum.map(&decode(&1, @suffix))}

      {:error, posix} ->
        {:error, {:storage_failure, posix}}
    end
  end

  # Always drop cached seqs so an externally deleted file does not block later appends.
  defp remove(state, session_id) do
    state = %{state | seqs: Map.delete(state.seqs, session_id)}

    case File.rm(path(state, session_id)) do
      :ok -> {:ok, state}
      {:error, :enoent} -> {{:error, {:unknown_session, session_id}}, state}
      {:error, posix} -> {{:error, {:storage_failure, posix}}, state}
    end
  end

  defp path(state, session_id), do: Path.join(state.dir, encode(session_id) <> @suffix)

  defp encode(name), do: URI.encode(name, &safe?/1)

  defp decode(name, suffix), do: name |> String.replace_suffix(suffix, "") |> URI.decode()

  defp safe?(byte) when byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9, do: true
  defp safe?(byte) when byte in [?-, ?_], do: true
  defp safe?(_byte), do: false

  defp config(opts) do
    known!(opts)

    %{
      name: name(Keyword.fetch!(opts, :name)),
      dir: dir(Keyword.fetch!(opts, :dir)),
      sync: sync(Keyword.get(opts, :sync, false))
    }
  end

  defp known!(opts) do
    case Keyword.keys(opts) -- @known do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{inspect(unknown)} are not a JSONL store's options, " <>
                "which are #{inspect(@known)}"
    end
  end

  defp name(name) when is_atom(name), do: name

  defp name(name) do
    raise ArgumentError, ":name must be an atom. Got #{inspect(name)}"
  end

  defp dir(dir) when is_binary(dir) do
    if File.dir?(dir) do
      dir
    else
      raise ArgumentError, ":dir must be an existing directory. Got #{inspect(dir)}"
    end
  end

  defp dir(dir) do
    raise ArgumentError, ":dir must be an existing directory. Got #{inspect(dir)}"
  end

  defp sync(sync) when is_boolean(sync), do: sync

  defp sync(sync) do
    raise ArgumentError, ":sync must be true or false. Got #{inspect(sync)}"
  end
end
