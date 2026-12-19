defmodule Pea.Runtime.Env do
  @moduledoc false
  # Owns a session's env. Started first under the session supervisor, so it stops
  # last, after the server and every background task. Traps exits so `terminate/2`
  # stops the env it started. A `{:shared, env}` belongs to another session and is
  # never stopped here.

  use GenServer

  alias Pea.Runtime.Registry
  alias Pea.Tool.Context

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: Registry.via({:env, session_id}))
  end

  @doc """
  Returns the session's started env.
  """
  @spec get(String.t()) :: Pea.Env.t()
  def get(session_id) when is_binary(session_id) do
    GenServer.call(Registry.via({:env, session_id}), :get)
  end

  @impl GenServer
  def init(opts) do
    case Keyword.fetch!(opts, :env) do
      {:shared, {module, _state} = env} when is_atom(module) ->
        {:ok, %{env: env, owned?: false}}

      spec ->
        Process.flag(:trap_exit, true)

        case Pea.Env.start(spec, base(opts)) do
          {:ok, env} -> {:ok, %{env: env, owned?: true}}
          {:error, text} -> {:stop, {:shutdown, {:env, text}}}
        end
    end
  end

  @impl GenServer
  def handle_call(:get, _from, state), do: {:reply, state.env, state}

  @impl GenServer
  def terminate(_reason, %{owned?: true, env: env}), do: Pea.Env.stop(env)
  def terminate(_reason, _state), do: :ok

  # The root's default comes from `Pea.Tool.Context.new/1`, the same one the tools get.
  defp base(opts) do
    root = opts |> Keyword.take([:root]) |> Context.new() |> Map.fetch!(:root)

    [root: root, session_id: Keyword.fetch!(opts, :session_id)]
  end
end
