defmodule Pea.Runtime.SessionSupervisor do
  @moduledoc """
  Supervises one session's processes.

  Each session runs under its own supervisor. `Pea.start_session/1` starts one
  under Pea's application. To start sessions under your own `DynamicSupervisor`,
  pass this module to `DynamicSupervisor.start_child/2`.

      children = [
        {DynamicSupervisor, name: MyApp.Sessions, strategy: :one_for_one}
      ]

      {:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

      :ok = Pea.subscribe("s3")

      {:ok, _session_supervisor} =
        DynamicSupervisor.start_child(
          MyApp.Sessions,
          {Pea.Runtime.SessionSupervisor, session_id: "s3", model: model}
        )

  It takes `Pea.Runtime.Server.start_link/1`'s options.

  ## Children

  Started in this order:

    * the session's env, when `:env` is given. It starts the driver and stops it
      when the session stops.
    * a `DynamicSupervisor` for the session's background tasks.
    * a `Task.Supervisor` for the session's tool batches and compactions.
    * the `Pea.Runtime.Server` serving the session.

  The strategy is `:one_for_all`. When any child crashes, all of them restart.
  Background tasks, tool batches and compactions stop. The server reads its log
  back from the store.

  ## Stopping

  When the server stops on its own, the supervisor stops with it. `Pea.stop_session/1`
  stops the supervisor and returns once every child is down.

  `child_spec/1` is `:transient`. A session that exceeds the restart intensity
  stops and stays stopped.
  """

  use Supervisor

  alias Pea.Runtime.{Registry, Server}

  @doc """
  Builds the child spec for a session in your own supervision tree.

  `restart:` is `:transient`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @doc """
  Starts a session's supervisor and its children.

  Takes `Pea.Runtime.Server.start_link/1`'s options. `:session_id` is required.
  The supervisor is registered under `{:session, session_id}`.

  ## Failure

  Returns `{:error, {:shutdown, {:failed_to_start_child, Pea.Runtime.Server, reason}}}`
  when the server fails to start. `reason` is what `Pea.Runtime.Server.start_link/1`
  returns.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    Supervisor.start_link(__MODULE__, opts, name: Registry.via({:session, session_id}))
  end

  @impl Supervisor
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)

    # The env first, so it stops after everything that runs commands in it.
    env = if Keyword.has_key?(opts, :env), do: [{Pea.Runtime.Env, opts}], else: []

    children = [
      {DynamicSupervisor,
       name: Registry.via({:background_tasks, session_id}), strategy: :one_for_one},
      {Task.Supervisor, name: Registry.via({:foreground_task, session_id})},
      Server.child_spec(opts)
    ]

    Supervisor.init(env ++ children,
      strategy: :one_for_all,
      auto_shutdown: :any_significant
    )
  end
end
