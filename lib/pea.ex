defmodule Pea do
  @moduledoc """
  Starts, drives, and streams events for LLM agent sessions.

  Each session runs as a `Pea.Runtime.Server` (`:gen_statem`) under its own
  `Pea.Runtime.SessionSupervisor`. `start_session/1` starts one and subscribes
  the caller. `send/2` and `notify/3` start a turn when the session is idle, or
  queue the input for the next model call when a turn is in flight.
  `interrupt/2` stops the turn in flight so queued messages can start the next
  turn at once. Subscribers receive `{:pea_session, session_id, event}` messages
  (see `t:Pea.Runtime.Server.event/0`); any process can subscribe with
  `subscribe/1`.

  A session combines a `Pea.Model`, optional `Pea.Tool` modules, a `Pea.Storage`
  backend, a `Pea.Env` where tools run commands and file operations, and an
  optional `Pea.Compactor`. To drive the turn loop as a pure state machine
  without a process, use `Pea.Core`; to call a model directly without a session,
  use `Pea.API`.

      defmodule Assistant do
        use GenServer

        def start_link(model), do: GenServer.start_link(__MODULE__, model)

        def ask(assistant, text), do: GenServer.cast(assistant, {:ask, text})

        @impl true
        def init(model) do
          Pea.start_session(system: "Answer in one sentence.", model: model)
        end

        @impl true
        def handle_cast({:ask, text}, session) do
          :ok = Pea.send(session, text)
          {:noreply, session}
        end

        @impl true
        def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
          IO.write(delta)
          {:noreply, session}
        end

        def handle_info({:pea_session, _session, {:turn_end, _reason}}, session) do
          IO.puts("")
          {:noreply, session}
        end

        def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
      end

      {:ok, assistant} = Assistant.start_link(Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M"))
      Assistant.ask(assistant, "What is the wingspan of an African swallow?")
  """

  import Kernel, except: [send: 2]

  alias Pea.BackgroundTask
  alias Pea.Content
  alias Pea.Message
  alias Pea.Runtime.Registry
  alias Pea.Runtime.{Server, SessionSupervisor, Subscribers}

  @typedoc "A session's id or the pid of its process."
  @type session :: String.t() | pid()

  @doc """
  Starts a session and returns its id.

  The session runs under its own `Pea.Runtime.SessionSupervisor`, which Pea's
  application supervises. It outlives the caller. A crashed session restarts and
  reads its log. One that crashes more than three times in five seconds stops.
  To run a session in your own supervision tree, see
  [How to run an agent session](how-to-run-an-agent-session.md).

  ## Options

    * `:model` - required. The `t:Pea.Model.t/0` every call uses, as `Pea.Model.new/3`
      builds one.
    * `:session_id` - the id the session is logged under.
      Defaults to `Pea.Session.new_id/0`.
    * `:system` - the system prompt. Defaults to `nil`.
    * `:subscribe` - whether the caller is subscribed to the session's events, as
      `subscribe/1` does. Defaults to `true`.
    * `:storage` - a `t:Pea.Storage.t/0` pair. Defaults to `Pea.Storage.default/0`.
    * `:tools` - `t:Pea.Tool.t/0`s the model may call. Defaults to `[]`.
    * `:codemode` - `Pea.Tool.Codemode` options. Tools with `codemode: :on` or
      `codemode: :only` need it. See `Pea.Tool.build_list/2`.
    * `:root` - the directory tools run against. Defaults to `File.cwd!/0`.
    * `:env` - a `t:Pea.Env.spec/0` the session starts with `:root` and stops when
      it stops. Tools run commands and file operations in it. `{:shared, env}` uses
      a started `t:Pea.Env.t/0` and never stops it. Defaults to a `Pea.Env.Local`
      on `:root`. A driver that can't start returns
      `{:error, {:shutdown, {:env, text}}}`.
    * `:compactor` - a `t:Pea.Compactor.spec/0`. Defaults to `nil`.
    * `:retry` - a `Pea.Retry` policy or its options. Defaults to
      `Pea.Retry.new([])`. `retry: [max_retries: 0]` turns retries off.

  ## Failure

  Returns `{:error, {:already_started, pid}}` if a session is already running
  under `:session_id`, `{:error, {:shutdown, {:storage_unreadable, reason}}}` if
  the store cannot be read, or `{:error, {:shutdown, {:env, text}}}` if `:env`
  fails to start. Raises `ArgumentError` on unknown options or invalid `:tools`
  or `:retry` options.
  """
  @spec start_session(keyword()) :: {:ok, String.t()} | {:error, term()}
  def start_session(opts \\ []) when is_list(opts) do
    {subscribe?, opts} = Keyword.pop(opts, :subscribe, true)
    session_id = Keyword.get_lazy(opts, :session_id, &Pea.Session.new_id/0)
    session = Keyword.put(opts, :session_id, session_id)

    # Before the start, so the caller hears the session's first events. A failed start
    # takes back only a subscription this call added.
    subscribed? = subscribe? and not Subscribers.subscribed?(session_id)
    if subscribed?, do: Subscribers.subscribe(session_id)

    child = Supervisor.child_spec({SessionSupervisor, session}, restart: :temporary)

    case DynamicSupervisor.start_child(Pea.Runtime.Sessions, child) do
      {:ok, _pid} ->
        {:ok, session_id}

      {:error, reason} ->
        if subscribed?, do: Subscribers.unsubscribe(session_id)
        {:error, unwrapped(reason, session_id)}
    end
  end

  # The server's own reason, as `Pea.Runtime.Server.start_link/1` returned it, and the
  # server's pid for a session already running.
  defp unwrapped({:shutdown, {:failed_to_start_child, Server, reason}}, _session_id), do: reason

  defp unwrapped({:shutdown, {:failed_to_start_child, Pea.Runtime.Env, reason}}, _id),
    do: reason

  defp unwrapped({:already_started, _supervisor}, session_id),
    do: {:already_started, Registry.whereis(session_id)}

  defp unwrapped(reason, _session_id), do: reason

  @doc """
  Sends a user message to a session and returns once the session has it.

  A string becomes a `Pea.Message.user/2`. A message to an idle session starts
  a turn. A message during a turn is queued and does not reach the generation in
  flight. Queued messages go into the log before the session's next model call,
  in the order they arrived. A message queued when the turn ends starts the next
  turn. The queue has no cap.

  Returns `{:error, :not_found}` when no session is running under the id.
  """
  @spec send(session(), String.t() | Message.User.t()) :: :ok | {:error, :not_found}
  def send(session, message)

  def send(session, text) when is_binary(text), do: send(session, Message.user(text))

  def send(session, %Message.User{} = message) do
    with {:ok, pid} <- fetch(session), do: Server.send_message(pid, message)
  end

  @doc """
  Sends a notification to a session and returns once the session has it.

  A notification is a message from something other than the user. A string
  becomes one text block. The session records it as a
  `Pea.Session.Entry.Notification` and renders it to the model as a user
  message that opens with a line naming the source. It starts a turn on an
  idle session and is queued on a busy one, exactly as `send/2`'s messages are.
  See [How to send a notification](how-to-send-a-notification.md).

      Pea.notify(session, "build finished", source: "ci")

  ## Options

    * `:source` - who sent it, as a string. Defaults to `"host"`.

  Returns `{:error, :not_found}` when no session is running under the id.
  """
  @spec notify(session(), String.t() | [Content.t()], keyword()) :: :ok | {:error, :not_found}
  def notify(session, content, opts \\ [])

  def notify(session, text, opts) when is_binary(text) and is_list(opts) do
    notify(session, [Content.text(text)], opts)
  end

  def notify(session, content, opts) when is_list(content) and is_list(opts) do
    source = Keyword.get(opts, :source, "host")

    with {:ok, pid} <- fetch(session),
         do: Server.notify_session(pid, source, content)
  end

  @doc """
  Lists a session's running background tasks, in start order.

  Each is a `t:Pea.BackgroundTask.description/0`. See
  [How to run a background task](how-to-run-a-background-task.md).

      [%{id: "t7qx2m", kind: "bash", summary: "rails server", actions: [{"stop", _}, {"logs", _}]}] =
        Pea.tasks(session)

  Returns `{:error, :not_found}` when no session is running under the id.
  """
  @spec tasks(session()) :: [Pea.BackgroundTask.description()] | {:error, :not_found}
  def tasks(session) do
    with {:ok, session_id} <- fetch_id(session), do: BackgroundTask.list(session_id)
  end

  @doc """
  Performs an action on one of a session's background tasks and returns its reply.

  `id` is the task's id and `action` one of the actions it lists. `args` is the
  action's arguments, a string-keyed map.

      {:ok, logs} = Pea.task_action(session, "t7qx2m", "logs", %{"tail_bytes" => 500})
      {:ok, _summary} = Pea.task_action(session, "t7qx2m", "stop")

  ## Options

    * `:timeout` - milliseconds to wait for the reply. Defaults to `30_000`.

  Returns `{:error, :not_found}` when no session is running under the id, or
  no task under `id`.
  """
  @spec task_action(session(), String.t(), String.t(), map(), keyword()) ::
          Pea.BackgroundTask.reply() | {:error, :not_found}
  def task_action(session, id, action, args \\ %{}, opts \\ [])
      when is_binary(id) and is_binary(action) and is_map(args) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, if(action == "wait", do: :infinity, else: 30_000))

    with {:ok, session_id} <- fetch_id(session) do
      case BackgroundTask.whereis(session_id, id) do
        nil -> {:error, :not_found}
        task -> BackgroundTask.action(task, action, args, timeout)
      end
    end
  end

  @doc """
  Subscribes the calling process to a session's events.

  The caller receives every event the session sends from here on. The session
  doesn't have to be running yet. A session can have any number of subscribers.
  Subscribing twice has no extra effect.

      :ok = Pea.subscribe("s3")
      :ok = Pea.send("s3", "What is a fold?")

      receive do
        {:pea_session, "s3", {:text_delta, _index, delta}} -> delta
      end

  The subscription lasts until the caller exits or calls `unsubscribe/1`. It
  covers a session that restarts or starts again under the same id. Events sent
  before the call are not replayed. Read the log with `Pea.Storage.read_session/2`
  to catch up.
  """
  @spec subscribe(String.t()) :: :ok
  def subscribe(session_id) when is_binary(session_id), do: Subscribers.subscribe(session_id)

  @doc """
  Ends the calling process's subscription to a session.

  Returns `:ok` whether or not the caller was subscribed.

      :ok = Pea.unsubscribe("s3")
  """
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(session_id) when is_binary(session_id), do: Subscribers.unsubscribe(session_id)

  @doc """
  Abandons the turn in flight and keeps the session.

  The generation is cancelled or the tool batch is killed. The log records the
  partial assistant message, an error result for every unanswered tool call,
  and an interruption entry. The turn ends with `{:turn_end, :aborted}` and no
  error entry. Asynchronous, idempotent, and safe on an idle session.

  `reason` says what happens to the queued messages.

    * `:steer` - they start the next turn. The default.
    * `:stop` - they are dropped and the session stays idle. The session is
      not stopped. See `stop_session/1`.

  Any other reason raises `ArgumentError`. See
  [How to steer a running session](how-to-steer-a-running-session.md).
  """
  @spec interrupt(session(), :steer | :stop) :: :ok | {:error, :not_found}
  def interrupt(session, reason \\ :steer)

  def interrupt(session, reason) when reason in [:steer, :stop] do
    with {:ok, pid} <- fetch(session), do: Server.interrupt(pid, reason)
  end

  def interrupt(_session, reason) do
    raise ArgumentError, "interrupt reason must be :steer or :stop, got: #{inspect(reason)}"
  end

  @doc """
  Stops a session and any generation it is streaming.

  Stops the session's `Pea.Runtime.SessionSupervisor`, whichever supervisor
  started it. Returns once the server, its background tasks, and its owned env
  have exited. A server still busy after ten seconds is killed. Starting one
  under the same id continues it. The default store keeps a stopped session's
  log for `Pea.Config.default_storage_ttl/0`.
  """
  @spec stop_session(session()) :: :ok | {:error, :not_found}
  def stop_session(session) do
    with {:ok, pid} <- fetch(session),
         supervisor when is_pid(supervisor) <- Registry.whereis({:session, Registry.id_of(pid)}) do
      stop(supervisor)
    else
      _none -> {:error, :not_found}
    end
  end

  # The session supervisor, not the server: its stop returns once every child is down,
  # and the server stops first. `:shutdown` is what a supervisor sends, so a
  # `:transient` child of a host's tree stays stopped. The wait is the server's
  # `shutdown:`, after which the supervisor kills it, so no timeout here. A session
  # that dies between the lookup and the stop is a `noproc` here, and `not_found` to
  # the caller.
  defp stop(supervisor) do
    Supervisor.stop(supervisor, :shutdown, :infinity)
  catch
    :exit, {:noproc, _call} -> {:error, :not_found}
  end

  @doc """
  Returns the pid serving a session, or `nil` if none is running under it.
  """
  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id) when is_binary(session_id), do: Registry.whereis(session_id)

  @doc """
  Returns the state a session is in, or `nil` if no session is running under it.

  One of `:idle`, `:streaming`, `:cancelling`, `:executing_tools`, `:compacting`
  or `:backing_off`, as `Pea.Runtime.Server` documents them. Reads from the
  session registry without messaging the session process, so it answers at once
  even while the session is busy inside a callback. The registry is written as a
  transition lands, and an event goes out a moment before that: a subscriber
  reading the state on receipt of `{:turn_end, reason}` can still see the old
  one. A session that has just been stopped may still answer until the registry
  notices its exit.
  """
  @spec status(session()) :: atom() | nil
  def status(pid) when is_pid(pid) do
    case Registry.id_of(pid) do
      session_id when is_binary(session_id) -> Registry.status(session_id)
      _not_a_session -> nil
    end
  end

  def status(session_id) when is_binary(session_id), do: Registry.status(session_id)

  defp fetch(pid) when is_pid(pid) do
    case Registry.id_of(pid) do
      session_id when is_binary(session_id) -> {:ok, pid}
      _not_a_session -> {:error, :not_found}
    end
  end

  defp fetch(session_id) when is_binary(session_id) do
    case Registry.whereis(session_id) do
      nil -> {:error, :not_found}
      pid -> {:ok, pid}
    end
  end

  defp fetch_id(session) do
    with {:ok, pid} <- fetch(session), do: {:ok, Registry.id_of(pid)}
  end
end
