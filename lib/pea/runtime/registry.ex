defmodule Pea.Runtime.Registry do
  @moduledoc false

  @typedoc "Session id under which a session process is registered."
  @type key :: String.t()

  @typedoc "`{session_id, task_id}` key for a background task process."
  @type task_key :: {String.t(), String.t()}

  @typedoc "`{kind, session_id}` key for one of a session's supervisor or env processes."
  @type supervisor_key ::
          {:session | :background_tasks | :foreground_task | :env, String.t()}

  @typedoc "Any key in the registry."
  @type any_key :: key() | task_key() | supervisor_key()

  @doc """
  Returns a `:via` tuple for registering or addressing a session process,
  background task, supervisor, or env process.

  A session entry stores the server's state atom (initially `:idle`). A
  background task entry stores its monotonic start order from
  `System.unique_integer/1`. A supervisor or env entry stores `nil`.

  ## Examples

      iex> Pea.Runtime.Registry.via("session-1")
      {:via, Registry, {Pea.Runtime.Registry, "session-1", :idle}}

      iex> {:via, Registry, {Pea.Runtime.Registry, {"session-1", "t7qx2m"}, order}} =
      ...>   Pea.Runtime.Registry.via({"session-1", "t7qx2m"})
      iex> is_integer(order)
      true

      iex> Pea.Runtime.Registry.via({:background_tasks, "session-1"})
      {:via, Registry, {Pea.Runtime.Registry, {:background_tasks, "session-1"}, nil}}
  """
  @spec via(any_key()) :: {:via, module(), {module(), any_key(), atom() | integer()}}
  def via(session_id) when is_binary(session_id) do
    {:via, Registry, {__MODULE__, session_id, :idle}}
  end

  def via({session_id, task_id} = key) when is_binary(session_id) and is_binary(task_id) do
    {:via, Registry, {__MODULE__, key, System.unique_integer([:monotonic])}}
  end

  def via({kind, session_id} = key)
      when kind in [:session, :background_tasks, :foreground_task, :env] and
             is_binary(session_id) do
    {:via, Registry, {__MODULE__, key, nil}}
  end

  @doc """
  Returns the state of the server for `session_id`, or `nil` if no process is
  registered.

  Reads from ETS without calling the server process.
  """
  @spec status(key()) :: atom() | nil
  def status(session_id) when is_binary(session_id) do
    case Registry.lookup(__MODULE__, session_id) do
      [{_pid, state}] -> state
      [] -> nil
    end
  end

  @doc """
  Updates the calling session server's state in its registry entry.

  Must be called by the registered session process itself.
  """
  @spec put_status(key(), atom()) :: :ok
  def put_status(session_id, state) when is_binary(session_id) and is_atom(state) do
    {_new, _old} = Registry.update_value(__MODULE__, session_id, fn _old -> state end)
    :ok
  end

  @doc """
  Returns the pid registered under `key`, or `nil` if none is registered.
  """
  @spec whereis(any_key()) :: pid() | nil
  def whereis(key) when is_binary(key) or tuple_size(key) == 2 do
    case Registry.lookup(__MODULE__, key) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Returns the key `pid` is registered under, or `nil` if `pid` is not registered.
  """
  @spec id_of(pid()) :: any_key() | nil
  def id_of(pid) when is_pid(pid) do
    case Registry.keys(__MODULE__, pid) do
      [key] -> key
      [] -> nil
    end
  end

  @doc """
  Returns the running background tasks for `session_id` as `{task_id, pid}`
  pairs in start order.

  ## Examples

      iex> Pea.Runtime.Registry.tasks("no-such-session")
      []
  """
  @spec tasks(key()) :: [{String.t(), pid()}]
  def tasks(session_id) when is_binary(session_id) do
    __MODULE__
    |> Registry.select([{{{session_id, :"$1"}, :"$2", :"$3"}, [], [{{:"$3", :"$1", :"$2"}}]}])
    |> Enum.sort()
    |> Enum.map(fn {_order, id, pid} -> {id, pid} end)
  end

  @doc """
  Returns whether a process is serving `session_id`.

  ## Examples

      iex> Pea.Runtime.Registry.running?("no-such-session")
      false
  """
  @spec running?(String.t()) :: boolean()
  def running?(session_id) when is_binary(session_id), do: whereis(session_id) != nil

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)
end
