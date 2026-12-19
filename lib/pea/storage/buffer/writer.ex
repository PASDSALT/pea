defmodule Pea.Storage.Buffer.Writer do
  @moduledoc false

  use GenServer

  alias Pea.Runtime.Registry
  alias Pea.Runtime.Telemetry
  alias Pea.Session.Codec
  alias Pea.Storage
  alias Pea.Storage.Buffer
  alias Pea.Storage.Buffer.Lock
  alias Pea.Storage.Memory

  @doc false
  @spec start_link(Buffer.config()) :: GenServer.on_start()
  def start_link(%{name: name} = config) do
    GenServer.start_link(__MODULE__, config, name: name)
  end

  @impl GenServer
  def init(config) do
    Process.flag(:trap_exit, true)

    {:ok, schedule_sweep(schedule_flush(config))}
  end

  @impl GenServer
  def handle_call(:flush, _from, config) do
    {:reply, flushed(config), config}
  end

  @impl GenServer
  def handle_call({:delete_session, session_id}, _from, config) do
    {:reply, delete(config, session_id), config}
  end

  @impl GenServer
  def handle_cast(:flush, config) do
    _ = flushed(config)

    {:noreply, config}
  end

  @impl GenServer
  def handle_info(:flush, config) do
    _ = flushed(config)

    {:noreply, schedule_flush(config)}
  end

  @impl GenServer
  def handle_info(:sweep, config) do
    sweep(config)

    {:noreply, schedule_sweep(config)}
  end

  @impl GenServer
  def terminate(_reason, config) do
    _ = flushed(config)

    :ok
  end

  defp flushed(%{storage: nil} = _config), do: :ok

  defp flushed(%{flush: :sync} = _config), do: :ok

  defp flushed(%{flush: {every, _or_after}} = config) do
    started_at = System.monotonic_time()
    {result, written} = drain(config, every, 0)

    Telemetry.flush_stopped(config.name, started_at, written, %{
      pending: :ets.info(config.pending, :size),
      result: result
    })

    result
  end

  defp drain(config, every, written) do
    case entry_keys(config, every) do
      [] ->
        {:ok, written}

      keys ->
        case write_locked(config, keys) do
          {:ok, count} -> drain(config, every, written + count)
          {:error, reason} -> {{:error, reason}, written}
        end
    end
  end

  defp write_locked(config, keys) do
    Lock.sessions(config, Enum.map(keys, &elem(&1, 0)), fn -> write(config, keys) end)
  end

  defp entry_keys(config, every) do
    case :ets.select(config.pending, [{{:"$1", :_}, [], [:"$1"]}], every) do
      :"$end_of_table" -> []
      {keys, _cont} -> keys
    end
  end

  defp write(_config, []), do: {:ok, 0}

  defp write(config, keys) do
    with {:ok, entries} <- entries(config, keys) do
      write_entries(config, keys, entries)
    end
  end

  defp write_entries(config, keys, entries) do
    case Storage.append(config.storage, entries) do
      :ok ->
        Enum.each(keys, &:ets.delete(config.pending, &1))

        {:ok, length(keys)}

      {:error, {:seq_taken, key}} ->
        settled(config, keys, key)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Treat `{:seq_taken, key}` as flushed if the backend already holds the same entry.
  defp settled(config, keys, key) do
    if key in keys and landed?(config, key) do
      :ets.delete(config.pending, key)

      with {:ok, count} <- write(config, List.delete(keys, key)), do: {:ok, count + 1}
    else
      {:error, {:seq_taken, key}}
    end
  end

  # Compare via `Codec.encode/1` so unpersisted fields are ignored.
  defp landed?(config, {session_id, seq} = key) do
    with [{^key, pending}] <- :ets.lookup(config.entries, key),
         {:ok, stored} <- Storage.read_session(config.storage, session_id),
         %{} = entry <- Enum.find(stored, &(&1.seq == seq)) do
      Codec.encode(entry) == Codec.encode(pending)
    else
      _missing -> false
    end
  end

  defp entries(config, keys) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, entries} ->
      case :ets.lookup(config.entries, key) do
        [{^key, entry}] -> {:cont, {:ok, [entry | entries]}}
        [] -> {:halt, {:error, {:storage_failure, {:missing_buffer_entry, key}}}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  # Serialized through the writer so a delete cannot race an in-flight flush.
  defp delete(config, session_id) do
    Lock.sessions(config, [session_id], fn -> delete_locked(config, session_id) end)
  end

  defp delete_locked(config, session_id) do
    :ets.delete(config.complete, session_id)
    :ets.select_delete(config.pending, [{{{session_id, :_}, :_}, [], [true]}])
    :ets.delete(config.touched, session_id)

    buffered = Memory.delete_session(config.entries, session_id)

    settle_delete(buffered, backend_delete(config, session_id))
  end

  defp settle_delete(buffered, backend) do
    case {buffered, backend} do
      {_buffered, {:error, {:storage_failure, _term} = reason}} -> {:error, reason}
      {:ok, _backend} -> :ok
      {_buffered, :ok} -> :ok
      {error, _backend} -> error
    end
  end

  defp backend_delete(%{storage: nil} = _config, _session_id), do: {:error, :no_backend}

  defp backend_delete(config, session_id) do
    Storage.delete_session(config.storage, session_id)
  end

  defp sweep(%{ttl: :infinity} = _config), do: :ok

  defp sweep(config) do
    started_at = System.monotonic_time()
    cutoff = System.monotonic_time(:millisecond) - config.ttl

    evicted =
      config.touched
      |> :ets.select([{{:"$1", :"$2"}, [{:<, :"$2", cutoff}], [:"$1"]}])
      |> Enum.count(&evict(config, &1, cutoff))

    Telemetry.sweep_stopped(config.name, started_at, evicted)
  end

  defp evict(config, session_id, cutoff) do
    Lock.sessions(config, [session_id], fn ->
      stale? =
        case :ets.lookup(config.touched, session_id) do
          [{^session_id, touched}] -> touched < cutoff
          [] -> false
        end

      if not stale? or pending?(config, session_id) or Registry.running?(session_id) do
        false
      else
        :ets.delete(config.complete, session_id)
        :ets.delete(config.touched, session_id)
        Memory.delete_session(config.entries, session_id) == :ok
      end
    end)
  end

  defp pending?(config, session_id) do
    case :ets.select(config.pending, [{{{session_id, :_}, :_}, [], [true]}], 1) do
      :"$end_of_table" -> false
      {[true], _cont} -> true
    end
  end

  defp schedule_flush(%{storage: nil} = config), do: config

  defp schedule_flush(%{flush: :sync} = config), do: config

  defp schedule_flush(%{flush: {_every, or_after}} = config) do
    Process.send_after(self(), :flush, or_after)

    config
  end

  defp schedule_sweep(%{ttl: :infinity} = config), do: config

  defp schedule_sweep(%{ttl: ttl} = config) do
    Process.send_after(self(), :sweep, max(div(ttl, 10), 10))

    config
  end
end
