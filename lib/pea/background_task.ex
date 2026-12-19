defmodule Pea.BackgroundTask do
  # Set before the moduledoc so the defaults it quotes are the ones the code reads.
  @default_ring_bytes 65_536
  @default_tail_bytes 4_096

  # Lowercase Crockford base32. A taken id is drawn again, at most this many times.
  @id_alphabet ~c"0123456789abcdefghjkmnpqrstvwxyz"
  @id_length 5
  @id_attempts 3

  @moduledoc """
  Behaviour and process for session-owned background tasks.

  A background task runs as a process under a session until it stops itself, an
  action stops it, or the session stops. Interrupting the session does not stop
  it. A tool starts a task with `start/4` inside `c:Pea.Tool.execute/2` and
  returns the task's id and actions to the model. The model acts on tasks through
  `Pea.Tool.ManageTask` and lists them through `Pea.Tool.ListTasks`.

  This module registers the task, handles the standard actions (`"stop"` and
  `"logs"`), maintains the output ring buffer, and forwards effects to the
  session.

      defmodule MyApp.Task.Counter do
        @behaviour Pea.BackgroundTask

        @impl true
        def init(start, _context), do: {:ok, start}

        @impl true
        def describe(count), do: %{kind: "counter", summary: "at \#{count}"}

        @impl true
        def actions(_count), do: [{"bump", "Add one and report the count."}]

        @impl true
        def handle_action("bump", _args, count) do
          {:reply, {:ok, "\#{count + 1}"}, count + 1, [{:log, "bumped\\n"}]}
        end

        @impl true
        def handle_info(_message, count), do: {:noreply, count, []}
      end

      # inside a tool's execute/2
      {:ok, id, actions} = Pea.BackgroundTask.start(context, MyApp.Task.Counter, 0)

  See [How to run a background task](how-to-run-a-background-task.md),
  [How to write a background task](how-to-write-a-background-task.md), and
  `Pea.BackgroundTask.ConformanceTest`.

  ## Effects

  `c:handle_action/3` and `c:handle_info/2` return a list of effects. The
  process performs them in order, then replies or stops.

      {:log, chunk}              # kept in the ring; subscribers receive {:task_output, id, chunk}
      {:notify, content}         # a notification into the session, from "task:<id>"
      {:notify, content, :logs}  # the same, with the tail of the output ring appended
      {:event, event}            # sent to the session's subscribers as-is

  `chunk` is a binary. `content` is a string or a list of `t:Pea.Content.t/0`.

  ## Actions

  Every task supports `"stop"` and `"logs"`. `"stop"` stops the process with
  reason `:shutdown` and replies with the task's summary. `"logs"` replies with
  the last `tail_bytes` of the output ring (from the action's arguments, or
  `:tail_bytes` from the task options).

  `c:actions/1` returns the task's custom actions, which are combined with
  `"stop"` and `"logs"`. Calling an unknown action returns an error listing the
  available actions. A task with no custom actions can omit `c:handle_action/3`.

  ## Exit

  The process traps exits, so exit signals from linked processes reach
  `c:handle_info/2` as `{:EXIT, pid, reason}`. `c:terminate/2` runs on every
  exit. Exits with reason `:normal` or `:shutdown` are silent; any other exit
  reason sends a notification to the session.

  ## Options

  `start/4` accepts:

    * `:ring_bytes` - maximum bytes kept in the output ring buffer. Defaults to
      `#{@default_ring_bytes}`.
    * `:tail_bytes` - default byte count returned by `"logs"` when `"tail_bytes"`
      is not passed in arguments. Defaults to `#{@default_tail_bytes}`.
  """

  use GenServer, restart: :temporary

  alias Pea.BackgroundTask.Context
  alias Pea.Content
  alias Pea.Runtime.Registry
  alias Pea.Tool

  @summary_bytes 80

  @typedoc "The callback module's state."
  @type state :: term()

  @typedoc "Action reply tuple. The tag sets `error?` on the tool result."
  @type reply :: {:ok, Tool.content()} | {:error, Tool.content()}

  @typedoc "An effect returned by a callback."
  @type effect ::
          {:log, binary()}
          | {:notify, Tool.content()}
          | {:notify, Tool.content(), :logs}
          | {:event, term()}

  @typedoc "An action tuple of `{name, description}`."
  @type action :: {name :: String.t(), doc :: String.t()}

  @typedoc "Task description returned by `describe/1` and `list/1`."
  @type description :: %{
          id: String.t(),
          kind: String.t(),
          summary: String.t(),
          actions: [action()]
        }

  @doc """
  Initializes the task state from `arg` and `context`.

  Returns `{:ok, state}`, or `{:error, reason}` to abort startup.
  """
  @callback init(arg :: term(), Context.t()) :: {:ok, state()} | {:error, term()}

  @doc "Returns the task's kind and a one-line summary of its current state."
  @callback describe(state()) :: %{kind: String.t(), summary: String.t()}

  @doc "Returns the task's custom actions. `\"stop\"` and `\"logs\"` are appended automatically."
  @callback actions(state()) :: [action()]

  @doc """
  Handles one of the actions listed by `c:actions/1`.

  `args` is the string-keyed map sent by the caller. Returning
  `{:stop, reply, state}` or `{:stop, reply, state, effects}` replies and stops
  the task with reason `:normal`.
  """
  @callback handle_action(name :: String.t(), args :: map(), state()) ::
              {:reply, reply(), state(), [effect()]}
              | {:stop, reply(), state(), [effect()]}
              | {:stop, reply(), state()}

  @doc "Handles a message received by the task process."
  @callback handle_info(message :: term(), state()) ::
              {:noreply, state(), [effect()]}
              | {:stop, reason :: term(), state(), [effect()]}
              | {:stop, reason :: term(), state()}

  @doc "Called when the task process exits."
  @callback terminate(reason :: term(), state()) :: term()

  @optional_callbacks handle_action: 3, terminate: 2

  @standard [
    {"stop", "Stop the task."},
    {"logs", "Return the last bytes of output. Takes tail_bytes."}
  ]

  defstruct [
    :module,
    :state,
    :context,
    :starter,
    ring: :queue.new(),
    ring_size: 0,
    ring_bytes: @default_ring_bytes,
    tail_bytes: @default_tail_bytes
  ]

  @doc """
  Returns the one-line summary of a prompt or a command, its first line cut to
  #{@summary_bytes} bytes.

  ## Examples

      iex> Pea.BackgroundTask.summary("rails server -p 3000")
      "rails server -p 3000"

      iex> Pea.BackgroundTask.summary("cd app\\nrails server")
      "cd app ..."
  """
  @spec summary(String.t()) :: String.t()
  def summary(text) when is_binary(text) do
    case String.split(text, "\n", parts: 2) do
      [line] -> cut(line, false)
      [line, _rest] -> cut(line, true)
    end
  end

  defp cut(line, more?) do
    line = String.trim(line)

    if byte_size(line) > @summary_bytes or more? do
      String.slice(line, 0, @summary_bytes) <> " ..."
    else
      line
    end
  end

  @doc """
  Returns the names of `actions`, comma-separated.

  ## Examples

      iex> Pea.BackgroundTask.action_names([{"send", "Send text."}, {"stop", "Stop."}])
      "send, stop"
  """
  @spec action_names([action()]) :: String.t()
  def action_names(actions) when is_list(actions) do
    Enum.map_join(actions, ", ", &elem(&1, 0))
  end

  @doc """
  Starts a background task under the session in `context`.

  `module` is the `Pea.BackgroundTask` callback module and `arg` is passed to
  `c:init/2`. Returns `{:ok, task_id, actions}`, including the standard `"stop"`
  and `"logs"` actions.

      {:ok, "t7qx2m", [{"stop", _}, {"logs", _}]} =
        Pea.BackgroundTask.start(context, MyApp.Task.Counter, 0)

  `task_id` is `"t"` followed by five random base32 characters. `c:init/2` runs
  synchronously with respect to the caller of `start/4`, without blocking the
  session process. Once running, the task announces itself to the session and
  subscribers receive `{:task_started, id, info}`. If the caller exits before
  `start/4` returns, the task stops without announcing itself.

  ## Errors

    * `{:error, :no_session}` - `context` has no session, or the session stopped
      during startup.
    * `{:error, :undescribed}` - the task exited before describing itself.
    * `{:error, reason}` - `c:init/2` returned `{:error, reason}`.

  See the module's options for `opts`.
  """
  @spec start(Tool.Context.t(), module(), term(), keyword()) ::
          {:ok, String.t(), [action()]} | {:error, term()}
  def start(context, module, arg, opts \\ [])

  def start(%Tool.Context{session: nil}, _module, _arg, _opts), do: {:error, :no_session}

  # This process starts the child, delivers it, and describes it. The child announces
  # itself to the session once delivered. `init/2` runs here, so a slow one never holds
  # the session.
  def start(%Tool.Context{session: session} = context, module, arg, opts)
      when is_pid(session) and is_atom(module) and is_list(opts) do
    case Registry.whereis({:background_tasks, context.session_id}) do
      nil -> {:error, :no_session}
      supervisor -> started(supervisor, context, {module, arg, opts}, @id_attempts)
    end
  end

  defp started(supervisor, context, {module, arg, opts} = task, attempts) do
    id = new_id()
    init_arg = {module, arg, task_context(context, id), opts, self()}

    case start_child(supervisor, init_arg) do
      {:error, {:already_started, _other}} when attempts > 1 ->
        started(supervisor, context, task, attempts - 1)

      {:ok, pid} ->
        send(pid, {__MODULE__, :delivered})

        with {:ok, %{actions: actions}} <- described(supervisor, pid),
             :ok <- session_alive(supervisor, pid, context.session) do
          {:ok, id, actions}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec new_id() :: String.t()
  def new_id do
    for _char <- 1..@id_length, into: "t", do: <<Enum.random(@id_alphabet)>>
  end

  defp task_context(%Tool.Context{} = context, id) do
    %Context{
      session: context.session,
      session_id: context.session_id,
      task_id: id,
      root: context.root,
      tool_call_id: context.tool_call_id,
      env: Tool.Context.env(context),
      session_opts: context.session_opts
    }
  end

  defp start_child(supervisor, init_arg) do
    DynamicSupervisor.start_child(supervisor, {__MODULE__, init_arg})
  catch
    :exit, _gone -> {:error, :no_session}
  end

  # A task that cannot describe itself has failed to start. The session reports it
  # stopped.
  defp described(supervisor, task) do
    case describe(task) do
      {:ok, description} ->
        {:ok, description}

      {:error, :not_found} ->
        terminated(supervisor, task)

        {:error, :undescribed}
    end
  end

  # A session stopping mid-start stops its server first, then the task's supervisor
  # once the task's init/2 returns. The task may still describe itself in between.
  defp session_alive(supervisor, task, session) do
    if Process.alive?(session) do
      :ok
    else
      terminated(supervisor, task)
      {:error, :no_session}
    end
  end

  defp terminated(supervisor, task) do
    _down = DynamicSupervisor.terminate_child(supervisor, task)

    :ok
  catch
    :exit, _gone -> :ok
  end

  @doc """
  Lists a session's running tasks, in start order.

  Returns `[]` for a session with no tasks, or no session running under `session_id`.

      [%{id: "t7qx2m", kind: "counter", summary: "at 0", actions: [{"bump", _}, {"stop", _}, {"logs", _}]}] =
        Pea.BackgroundTask.list(session_id)
  """
  @spec list(String.t()) :: [description()]
  def list(session_id) when is_binary(session_id) do
    for {_id, task} <- Registry.tasks(session_id), {:ok, description} <- [describe(task)] do
      description
    end
  end

  @doc """
  Returns the pid of a session's running task, or `nil`.

      pid = Pea.BackgroundTask.whereis(session_id, "t7qx2m")
      {:ok, _reply} = Pea.BackgroundTask.action(pid, "bump", %{})
  """
  @spec whereis(String.t(), String.t()) :: pid() | nil
  def whereis(session_id, task_id) when is_binary(session_id) and is_binary(task_id) do
    Registry.whereis({session_id, task_id})
  end

  @doc false
  @spec start_link({module(), term(), Context.t(), keyword(), pid()}) :: GenServer.on_start()
  def start_link({module, _arg, %Context{} = context, _opts, starter} = init_arg)
      when is_atom(module) and is_pid(starter) do
    key = {context.session_id, context.task_id}

    GenServer.start_link(__MODULE__, init_arg, name: Registry.via(key))
  end

  @doc """
  Performs an action on a running task and returns its reply.

  Handles both the standard actions (`"stop"`, `"logs"`) and the task's custom
  actions. Waits up to `timeout` milliseconds. Returns `{:error, :not_found}` if
  the task has already exited, or `{:error, message}` if the task times out or
  exits while handling the action.
  """
  @spec action(pid(), String.t(), map(), timeout()) :: reply() | {:error, :not_found}
  def action(pid, name, args, timeout \\ 30_000)

  def action(pid, "wait", args, timeout)
      when is_pid(pid) and is_map(args) do
    with {:ok, wait_ms} <- wait_timeout(args, timeout),
         {:ok, %{actions: actions}} <- describe(pid) do
      if List.keymember?(actions, "wait", 0) do
        await_exit(pid, wait_ms)
      else
        {:error, ~s(unknown action "wait". Actions: #{action_names(actions)})}
      end
    end
  end

  def action(pid, name, args, timeout)
      when is_pid(pid) and is_binary(name) and is_map(args) do
    GenServer.call(pid, {:action, name, args}, timeout)
  catch
    :exit, {:noproc, _call} ->
      {:error, :not_found}

    :exit, {:timeout, _call} ->
      {:error, "the task did not answer #{inspect(name)} within #{timeout}ms"}

    :exit, {reason, _call} ->
      {:error, "the task exited while answering #{inspect(name)}: #{inspect(reason)}"}
  end

  defp await_exit(pid, wait_ms) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, :noproc} ->
        {:error, :not_found}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:ok, "task finished (#{describe_exit(reason)})"}
    after
      wait_ms ->
        Process.demonitor(ref, [:flush])
        {:ok, "still running after #{wait_ms}ms"}
    end
  end

  defp wait_timeout(args, cap) do
    case Map.fetch(args, "timeout_ms") do
      :error -> {:ok, cap}
      {:ok, nil} -> {:ok, cap}
      {:ok, ms} when is_integer(ms) and ms > 0 -> {:ok, clamp_wait(ms, cap)}
      {:ok, _other} -> {:error, ~s("timeout_ms" must be a positive integer)}
    end
  end

  defp clamp_wait(ms, :infinity), do: ms
  defp clamp_wait(ms, cap), do: min(ms, cap)

  defp describe_exit(:normal), do: "normal"
  defp describe_exit(:shutdown), do: "stopped"
  defp describe_exit({:shutdown, _}), do: "stopped"
  defp describe_exit(reason), do: inspect(reason)

  @doc """
  Returns a running task's kind, summary, and actions.

  Returns `{:error, :not_found}` for a task that has exited.
  """
  @spec describe(pid()) :: {:ok, description()} | {:error, :not_found}
  def describe(pid) when is_pid(pid) do
    {:ok, GenServer.call(pid, :describe)}
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @impl GenServer
  def init({module, arg, %Context{} = context, opts, starter}) do
    # Trapped so a supervisor's shutdown reaches `terminate/2`, which is where a manager
    # closes a port or stops a child session. See the moduledoc.
    Process.flag(:trap_exit, true)

    # Watched until `start/4` delivers the task. See `handle_continue/2`.
    monitor = Process.monitor(starter)

    case module.init(arg, context) do
      {:ok, state} ->
        {:ok,
         %__MODULE__{
           module: module,
           state: state,
           context: context,
           starter: monitor,
           ring_bytes: Keyword.get(opts, :ring_bytes, @default_ring_bytes),
           tail_bytes: Keyword.get(opts, :tail_bytes, @default_tail_bytes)
         }, {:continue, :delivery}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Waits for `start/4` before anything else. A starter that dies first leaves a task
  # whose id no tool result carries, so the task stops unannounced. The announcement is
  # the first message the session gets from this process, so every later one follows it.
  @impl GenServer
  def handle_continue(:delivery, %__MODULE__{starter: starter, context: context} = task) do
    receive do
      {__MODULE__, :delivered} ->
        Process.demonitor(starter, [:flush])
        %{kind: kind, summary: summary} = task.module.describe(task.state)
        description = %{kind: kind, summary: summary}
        send(context.session, {:pea_task, context.task_id, {:started, self(), description}})

        {:noreply, %{task | starter: nil}}

      {:DOWN, ^starter, :process, _pid, _reason} ->
        {:stop, :shutdown, task}
    end
  end

  @impl GenServer
  def handle_call(:describe, _from, task) do
    %{kind: kind, summary: summary} = task.module.describe(task.state)

    {:reply, %{id: task.context.task_id, kind: kind, summary: summary, actions: actions(task)},
     task}
  end

  def handle_call({:action, "stop", _args}, _from, task) do
    %{kind: kind, summary: summary} = task.module.describe(task.state)

    {:stop, :shutdown, {:ok, "stopped #{task.context.task_id} (#{kind}: #{summary})"}, task}
  end

  def handle_call({:action, "logs", args}, _from, task) do
    bytes =
      case Map.get(args, "tail_bytes") do
        n when is_integer(n) and n > 0 -> n
        _other -> task.tail_bytes
      end

    {:reply, {:ok, tail(task, bytes)}, task}
  end

  def handle_call({:action, name, args}, _from, task) do
    if List.keymember?(task.module.actions(task.state), name, 0) do
      case task.module.handle_action(name, args, task.state) do
        {:reply, reply, state, effects} ->
          {:reply, reply!(reply), perform(%{task | state: state}, effects)}

        {:stop, reply, state, effects} ->
          {:stop, :normal, reply!(reply), perform(%{task | state: state}, effects)}

        {:stop, reply, state} ->
          {:stop, :normal, reply!(reply), %{task | state: state}}
      end
    else
      names = task |> actions() |> action_names()

      {:reply, {:error, "unknown action #{inspect(name)}. Actions: #{names}"}, task}
    end
  end

  @impl GenServer
  def handle_info(message, task) do
    case task.module.handle_info(message, task.state) do
      {:noreply, state, effects} -> {:noreply, perform(%{task | state: state}, effects)}
      {:stop, reason, state, effects} -> {:stop, reason, perform(%{task | state: state}, effects)}
      {:stop, reason, state} -> {:stop, reason, %{task | state: state}}
    end
  end

  @impl GenServer
  # The last message an announced task sends its session. A task killed outright sends
  # none, and the session reads its `:DOWN`.
  def terminate(reason, task) do
    if function_exported?(task.module, :terminate, 2) do
      task.module.terminate(reason, task.state)
    end

    if task.starter == nil do
      send(task.context.session, {:pea_task, task.context.task_id, {:stopped, reason}})
    end
  end

  defp actions(task), do: task.module.actions(task.state) ++ @standard

  # The three effects, in the order the callback listed them. Every one is a message to
  # the session, which is the one process that sends to subscribers and can turn a
  # notification into an input. Nothing is sent to subscribers from here.
  defp perform(task, effects) when is_list(effects) do
    Enum.reduce(effects, task, &effect(&2, &1))
  end

  defp effect(task, {:log, chunk}) when is_binary(chunk) do
    tell(task, {:log, chunk})

    ring(task, chunk)
  end

  defp effect(task, {:notify, text}) when is_binary(text) do
    effect(task, {:notify, [Content.text(text)]})
  end

  defp effect(task, {:notify, content}) when is_list(content) do
    tell(task, {:notify, content})

    task
  end

  defp effect(task, {:notify, text, :logs}) when is_binary(text) do
    effect(task, {:notify, [Content.text(text)], :logs})
  end

  defp effect(task, {:notify, content, :logs}) when is_list(content) do
    tail = Content.text("Last output:\n" <> tail(task, task.tail_bytes))

    effect(task, {:notify, content ++ [tail]})
  end

  defp effect(task, {:event, event}) do
    tell(task, {:event, event})

    task
  end

  defp tell(%__MODULE__{context: context}, payload) do
    send(context.session, {:pea_task, context.task_id, payload})
  end

  # Whole chunks: the oldest chunk goes once the total is over the cap. A chunk that is
  # alone over the cap is cut to its last `ring_bytes`.
  defp ring(task, chunk) do
    chunk = last_bytes(chunk, task.ring_bytes)

    trim(%{
      task
      | ring: :queue.in(chunk, task.ring),
        ring_size: task.ring_size + byte_size(chunk)
    })
  end

  defp trim(%{ring_size: size, ring_bytes: cap} = task) when size <= cap, do: task

  defp trim(task) do
    {{:value, oldest}, rest} = :queue.out(task.ring)

    trim(%{task | ring: rest, ring_size: task.ring_size - byte_size(oldest)})
  end

  defp tail(%__MODULE__{ring_size: 0}, _bytes), do: "(no output)"

  defp tail(%__MODULE__{ring: ring}, bytes) do
    ring |> :queue.to_list() |> IO.iodata_to_binary() |> last_bytes(bytes)
  end

  # The last `count` bytes, moved forward past any partial character a byte cut left
  # at the front, so what the model reads is text.
  defp last_bytes(binary, count) when byte_size(binary) <= count, do: binary

  defp last_bytes(binary, count) do
    binary |> binary_part(byte_size(binary), -count) |> valid_from_start()
  end

  defp valid_from_start(<<>>), do: <<>>

  defp valid_from_start(binary) do
    if String.valid?(binary),
      do: binary,
      else: binary |> binary_slice(1..-1//1) |> valid_from_start()
  end

  defp reply!({tag, content} = reply)
       when tag in [:ok, :error] and (is_binary(content) or is_list(content)),
       do: reply

  defp reply!(other) do
    raise ArgumentError,
          "a background task's action replied #{inspect(other)}, which is neither " <>
            "{:ok, content} nor {:error, content}, where content is a binary or a list " <>
            "of content blocks."
  end
end
