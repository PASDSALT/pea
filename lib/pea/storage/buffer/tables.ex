defmodule Pea.Storage.Buffer.Tables do
  @moduledoc false

  use GenServer

  alias Pea.Storage.Buffer
  alias Pea.Storage.Memory

  @doc false
  @spec start_link(Buffer.config()) :: GenServer.on_start()
  def start_link(config) do
    GenServer.start_link(__MODULE__, config)
  end

  @impl GenServer
  def init(%{name: name} = config) do
    Process.flag(:trap_exit, true)

    # Own the ETS tables in a separate process so a writer crash does not drop them.
    _ = Memory.new(config.entries, [:named_table])

    _ = :ets.new(config.pending, [:ordered_set, :public, :named_table, write_concurrency: true])
    _ = :ets.new(config.touched, [:set, :public, :named_table, write_concurrency: true])

    _ = :ets.new(config.complete, [:set, :public, :named_table])

    :persistent_term.put({Buffer, name}, config)

    {:ok, config}
  end

  @impl GenServer
  def terminate(_reason, %{name: name}) do
    :persistent_term.erase({Buffer, name})

    :ok
  end
end
