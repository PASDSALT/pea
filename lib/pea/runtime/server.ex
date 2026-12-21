defmodule Pea.Runtime.Server do
  @moduledoc """
  Runs one session as a process.

  A session process owns a `Pea.Core.State`, carries out the effects
  `Pea.Core.step/2` returns, and sends events to its subscribers. It is a
  `:gen_statem`. It runs under a `Pea.Runtime.SessionSupervisor`.
  `Pea.start_session/1` starts one and `Pea.send/2` sends to it. A server that
  starts a session in its `init/1` is subscribed to it and reads the events in
  `handle_info/2`.

      defmodule Assistant do
        use GenServer

        def start_link(model), do: GenServer.start_link(__MODULE__, model)

        @impl true
        def init(model) do
          {:ok, session} = Pea.start_session(system: "Answer in one sentence.", model: model)
          :ok = Pea.send(session, "What is the airspeed velocity of an unladen swallow?")
          {:ok, session}
        end

        @impl true
        def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
          IO.write(delta)
          {:noreply, session}
        end

        def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
      end

      Assistant.start_link(Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b"))

  ## States

    * `:idle` - nothing in flight. A user message or a notification starts a turn.
    * `:streaming` - a model call is in flight and its events are forwarded.
    * `:cancelling` - a model call was cancelled and the session is waiting for its last event.
    * `:executing_tools` - a tool batch is running under the session's supervisor.
    * `:compacting` - a compaction is running under the session's supervisor.
    * `:backing_off` - a model call failed and the session is waiting to call again.

  A turn alternates between `:streaming` and `:executing_tools` until the model
  stops making tool calls, then returns to `:idle`. The current state is readable
  through `Pea.status/1` without a message to the server.

  ## Events

  Each subscriber receives `{:pea_session, session_id, event}`. `event` is a
  `t:Pea.API.Event.t/0` forwarded from the model call, or one of:

      :turn_start                     # a turn started; its entries follow
      {:queued_messages, inputs}      # the queue changed; inputs is all of it, oldest first
      {:entries, entries}             # the log grew by these entries
      {:tool_output, id, chunk}       # a running tool printed this much, keyed by tool_call_id
      {:retrying, attempt, delay_ms}  # a model call failed; the next one goes out after delay_ms
      {:turn_end, reason}             # the turn ended, with a t:Pea.Core.Effect.halt_reason/0
      {:task_started, id, info}       # a background task started; info is %{kind, summary}
      {:task_output, id, chunk}       # a background task printed this much, keyed by task id
      {:task_stopped, id, reason}     # a background task exited with this reason

  A background task that forwards a child session's events sends them to the
  subscribers as they are, as `{:pea_session, child_id, event}`.

  ## Retries

  Monitors and retries failed model calls according to `:retry`. See
  [How to configure retries](how-to-configure-retries.md).

      Pea.start_session(model: model, retry: [max_retries: 3, base_ms: 500])

  ## Steering

  A message sent in `:idle` starts a turn. A message sent in `:backing_off`
  cancels the retry wait, appends any queued messages and the new message to the
  log, and calls the model at once. In any other state a message is queued in
  arrival order; queued messages are appended to the log before the next model
  call, after any tool results in flight. When the turn ends with messages still
  queued, they start the next turn. The queue has no cap. Notifications work the
  same way.

  `{:queued_messages, inputs}` carries the whole queue each time it changes. A
  queued message sends the new queue. Appending the queue to the log or dropping
  it on `interrupt(:stop)` sends `[]`.

  `interrupt/2` stops what is in flight and ends the turn with
  `{:turn_end, :aborted}`. It records the partial assistant message, a synthesized
  error result for every unanswered tool call, and a
  `Pea.Session.Entry.Interruption`. No error entry is written. With `:steer` the
  queued messages start the next turn. With `:stop` they are dropped.

  ## Background tasks

  Background tasks run under the session's `Pea.Runtime.SessionSupervisor`.
  `Pea.BackgroundTask.start/4` starts one. The session records a task when the
  task announces itself. `Pea.tasks/1` lists the running tasks.
  `Pea.task_action/5` acts on one. `interrupt/2` ends the turn without stopping
  running tasks. Stopping the session stops every task. A task that exits with a
  reason other than `:normal`, `:shutdown`, or `{:shutdown, reason}` reaches the
  model as a notification.

  ## Storage

  Every entry is appended to the store before it is announced. `init/1` reads
  the log back on every start. `Pea.Core.step/2`'s `:resume` continues a stored
  log from where it left off. `:storage` defaults to `Pea.Storage.default/0`.
  """

  @behaviour :gen_statem

  alias Pea.API
  alias Pea.API.{Event, Stream}
  alias Pea.Compactor
  alias Pea.Content
  alias Pea.Core
  alias Pea.Core.{Effect, State}
  alias Pea.Error
  alias Pea.Message
  alias Pea.Runtime.{Env, Registry, Subscribers, Telemetry}
  alias Pea.Session
  alias Pea.Session.Entry
  alias Pea.Storage
  alias Pea.Tool
  alias Pea.Tool.{Context, Runner}

  @enforce_keys [:core, :tool_context, :retry_policy]
  defstruct [
    :core,
    :tool_context,
    :retry_policy,
    :storage,
    :stream,
    :foreground_task,
    :turn_started_at,
    :call_started_at,
    attempt: 0,
    tools: [],
    tool_timeout: nil,
    tool_calls: [],
    queued_messages: [],
    background_tasks: %{}
  ]

  @typedoc false
  @type t :: %__MODULE__{
          core: State.t(),
          tool_context: Context.t(),
          retry_policy: Pea.Retry.t(),
          storage: Storage.t(),
          stream: Stream.t() | nil,
          attempt: non_neg_integer(),
          foreground_task: Task.t() | nil,
          turn_started_at: integer() | nil,
          call_started_at: integer() | nil,
          tools: [Tool.t()],
          tool_timeout: pos_integer() | nil,
          tool_calls: [Content.ToolCall.t()],
          queued_messages: [Core.input()],
          background_tasks: %{optional(String.t()) => task()}
        }

  @typedoc false
  @type task :: %{pid: pid(), monitor: reference(), kind: String.t(), started_at: integer()}

  @typedoc "What a subscriber is sent, wrapped as `{:pea_session, session_id, event}`."
  @type event ::
          Event.t()
          | :turn_start
          | {:queued_messages, [Core.input()]}
          | {:entries, [Entry.t()]}
          | {:tool_output, String.t(), binary()}
          | {:retrying, pos_integer(), non_neg_integer()}
          | {:turn_end, Effect.halt_reason()}
          | {:task_started, String.t(), %{kind: String.t(), summary: String.t()}}
          | {:task_output, String.t(), binary()}
          | {:task_stopped, String.t(), term()}

  # Every session option, this module's and `Pea.Core.State.new/1`'s. `init/1` refuses
  # any other key.
  @known [
    :session_id,
    :storage,
    :tools,
    :tool_timeout,
    :codemode,
    :root,
    :system,
    :compactor,
    :retry,
    :model,
    :env
  ]

  # How long an interrupt waits for a foreground task before killing it.
  @shutdown_timeout 5_000

  # Significant, so a server that stops on its own stops its session supervisor. The
  # shutdown covers an interrupt's `@shutdown_timeout` wait in the callback in flight.
  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      significant: true,
      shutdown: 10_000
    }
  end

  @doc """
  Starts a session, registered under its `:session_id`.

  Runs under a `Pea.Runtime.SessionSupervisor`, which starts it.

  ## Options

    * `:session_id` - required. The id every entry carries.
    * `:tools` - tool modules, each on its own or as a `{module, opts}` pair, as
      `t:Pea.Tool.t/0`. Defaults to `[]`.
    * `:codemode` - the `Pea.Tool.Codemode` options for tools with a `:codemode`
      option. `Pea.Tool.build_list/2` builds the session's tools from `:tools` and
      `:codemode`.
    * `:root` - the directory the tools run against, as `Pea.Tool.Context`'s `root`.
    * `:storage` - a `t:Pea.Storage.t/0` read at start and appended to on every step.
      Defaults to `Pea.Storage.default/0`.
    * `:retry` - a `Pea.Retry` policy or its options, as `Pea.Retry.new/1` takes.
      Defaults to `Pea.Retry.new([])`. `retry: [max_retries: 0]` turns retries off.
    * `:env` - a `t:Pea.Env.spec/0`, or `{:shared, env}`. The tool context's `env`
      is the one the session supervisor started.
    * `:model`, `:system`, `:compactor` - passed to
      `Pea.Core.State.new/1`, which documents them. `:model` is required.

  ## Failure

  Raises `ArgumentError` on any other key. Raises `ArgumentError` for a `:tools`
  list `Pea.Tool.build_list/2` refuses, and `JSV.BuildError` for a tool schema it
  cannot build. Raises `ArgumentError` for a `:retry` `Pea.Retry.new/1` refuses.

  Returns `{:error, {:shutdown, {:storage_unreadable, reason}}}` for a store that
  cannot be read or a log that `Pea.Session.Log.order/1` refuses.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | :ignore | {:error, term()}
  def start_link(opts) when is_list(opts) do
    :gen_statem.start_link(Registry.via(Keyword.fetch!(opts, :session_id)), __MODULE__, opts, [])
  end

  @doc """
  Sends a user message, starting a turn or queueing it.

  Asynchronous. The answer arrives as events. See `Pea.send/2`.
  """
  @spec send_message(pid(), Message.User.t()) :: :ok
  def send_message(pid, %Message.User{} = message) when is_pid(pid) do
    :gen_statem.cast(pid, {:user_message, message})
  end

  @doc """
  Sends a notification, starting a turn or queueing it.

  `source` names the sender and `content` is what it said. Asynchronous. Queued
  and delivered as a user message is. See `Pea.notify/3`.
  """
  @spec notify_session(pid(), String.t(), [Content.t()]) :: :ok
  def notify_session(pid, source, content)
      when is_pid(pid) and is_binary(source) and is_list(content) do
    :gen_statem.cast(pid, {:notification, source, content})
  end

  @doc """
  Abandons the turn in flight and keeps the session.

  `reason` is `:steer` or `:stop`. With `:steer` the queued messages are kept and
  start the next turn. With `:stop` they are cleared. Background tasks keep
  running either way. Asynchronous. The turn ends in `{:turn_end, :aborted}`.
  Idempotent, and on an idle session touches nothing but the queued messages. See
  `Pea.interrupt/2`.
  """
  @spec interrupt(pid(), :steer | :stop) :: :ok
  def interrupt(pid, reason) when is_pid(pid) and reason in [:steer, :stop] do
    :gen_statem.cast(pid, {:interrupt, reason})
  end

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(opts) do
    known!(opts)

    # The core gets tool declarations. `:root` and the tool modules stay here.
    session_id = Keyword.fetch!(opts, :session_id)
    tools = tools!(Keyword.get(opts, :tools, []), opts)
    tool_timeout = tool_timeout!(Keyword.get(opts, :tool_timeout))
    storage = Keyword.get_lazy(opts, :storage, &Storage.default/0)

    with {:ok, entries} <- resumed(storage, session_id) do
      model = Keyword.fetch!(opts, :model)
      retry_policy = Pea.Retry.new(Keyword.get(opts, :retry, []))

      # A stop from the session supervisor waits for the callback in flight.
      Process.flag(:trap_exit, true)

      # The core declares the tools and this process runs them, both from one list.
      data = %__MODULE__{
        core:
          State.new(
            session_id: session_id,
            system: Keyword.get(opts, :system),
            compactor: Keyword.get(opts, :compactor),
            entries: entries,
            tools: Enum.map(tools, &Tool.spec/1),
            model: model
          ),
        tool_context:
          tool_context(
            opts,
            session_id,
            env(opts, session_id),
            [
              model: model,
              storage: storage,
              retry: retry_policy
            ] ++ if(tool_timeout, do: [tool_timeout: tool_timeout], else: [])
          ),
        retry_policy: retry_policy,
        storage: storage,
        tools: tools,
        tool_timeout: tool_timeout
      }

      # Always. `:resume` returns no effects for a session that owes nothing.
      {:ok, :idle, data, [{:next_event, :internal, :resume}]}
    end
  end

  # Read at start, so a broken store fails `Pea.start_session/1`. `{:shutdown, _}` keeps
  # a `:transient` child from restarting into the same failure. An unknown session is a
  # new one.
  defp resumed(storage, session_id) do
    with {:ok, entries} <- Storage.read_session(storage, session_id),
         {:ok, ordered} <- Session.Log.order(entries) do
      {:ok, ordered}
    else
      {:error, {:unknown_session, ^session_id}} -> {:ok, []}
      {:error, reason} -> {:stop, {:shutdown, {:storage_unreadable, reason}}}
    end
  end

  defp tool_timeout!(nil), do: nil
  defp tool_timeout!(ms) when is_integer(ms) and ms > 0, do: ms

  defp tool_timeout!(other) do
    raise ArgumentError, "expected :tool_timeout to be a positive integer, got: #{inspect(other)}"
  end

  # A model option passed at the top level is refused with where it goes.
  defp known!(opts) do
    case Keyword.keys(opts) -- @known do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{inspect(unknown)} are not a session's options, which are " <>
                "#{inspect(@known)}. A model call's — max_tokens:, thinking: and the " <>
                "rest — go on the model, as " <>
                ~s|model: Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 200)|
    end
  end

  # `Pea.Tool.Context.new/1` holds the only `:root` default. `progress` and `session` are
  # this process: tools report to it and `Pea.BackgroundTask.start/4` calls it.
  # `Pea.Tool.Runner` puts each tool's options on its own call's context. `session_opts`
  # takes the root after `new/1` resolves it.
  defp tool_context(opts, session_id, env, session_opts) do
    context =
      opts
      |> Keyword.take([:root])
      |> Keyword.merge(
        session_id: session_id,
        progress: self(),
        session: self(),
        env: env
      )
      |> Context.new()

    %{context | session_opts: Keyword.put(session_opts, :root, context.root)}
  end

  # Started by the sibling the session supervisor runs before this process.
  defp env(opts, session_id) do
    if Keyword.has_key?(opts, :env), do: Env.get(session_id)
  end

  defp tools!(tools, opts) do
    case Tool.build_list(tools, opts) do
      {:ok, tools} -> tools
      {:error, text} -> raise ArgumentError, text
    end
  end

  @impl :gen_statem
  def handle_event(event_type, event, state, data)

  # Every transition writes the status to the registry, the initial one included. Only
  # this process may write it.
  def handle_event(:enter, _old_state, state, %__MODULE__{} = data) do
    Registry.put_status(key(data), state)
    :keep_state_and_data
  end

  # The two inputs that arrive from outside, answered by the state they arrive in.
  def handle_event(:cast, {:user_message, _message} = input, state, data) do
    arrived(input, state, data)
  end

  def handle_event(:cast, {:notification, _source, _content} = input, state, data) do
    arrived(input, state, data)
  end

  # One clause per state, so a new state fails here and never ignores an interrupt.
  # Each clause settles the queue before it stops anything. None stops a background task.

  # Nothing to record: no turn is running.
  def handle_event(:cast, {:interrupt, reason}, :idle, data) do
    {:keep_state, settled(data, reason)}
  end

  # The terminal event `Pea.API.cancel/1` guarantees is still to come. `:cancelling`
  # forwards events up to it and hands it to the core as an interruption.
  def handle_event(:cast, {:interrupt, reason}, :streaming, data) do
    API.cancel(data.stream)

    {:next_state, :cancelling, settled(data, reason)}
  end

  # The cancel is on its way. A stop after a steer still drops the queue.
  def handle_event(:cast, {:interrupt, reason}, :cancelling, data) do
    {:keep_state, settled(data, reason)}
  end

  # A batch that finished in the race returns real results, and the log records them.
  def handle_event(:cast, {:interrupt, reason}, :executing_tools, data) do
    data = settled(data, reason)

    results =
      case Task.shutdown(data.foreground_task, @shutdown_timeout) do
        {:ok, results} -> results
        _dead -> []
      end

    interrupted(idle(data), nil, results)
  end

  # A compaction that finished in the race is discarded.
  def handle_event(:cast, {:interrupt, reason}, :compacting, data) do
    data = settled(data, reason)
    _raced = Task.shutdown(data.foreground_task, @shutdown_timeout)

    interrupted(idle(data), nil, [])
  end

  # Leaving `:backing_off` cancels the retry timer.
  def handle_event(:cast, {:interrupt, reason}, :backing_off, data) do
    interrupted(settled(data, reason), nil, [])
  end

  # The turn clock starts only when `:resume` returns work. A session with nothing owed
  # gets no turn span.
  def handle_event(:internal, :resume, :idle, data) do
    case Core.step(data.core, :resume) do
      {[], core} -> {:keep_state, %{data | core: core}}
      {effects, core} -> carry_out(started(%{data | core: core}), effects)
    end
  end

  # Written before announced, so a subscriber that reads the store finds the entries.
  def handle_event(:internal, {:emit, entries}, _state, data) do
    persist!(data, entries)
    notify(data, {:entries, entries})

    :keep_state_and_data
  end

  # Queued inputs go into the log first. The call they plan comes back here with
  # nothing queued.
  def handle_event(:internal, :call_model, _state, %{queued_messages: [_ | _]} = data) do
    notify(data, {:queued_messages, []})
    {data, effects} = drained(data)

    carry_out(data, effects)
  end

  # A new request resets the failure count. Retries call `send_request/1` directly.
  def handle_event(:internal, :call_model, _state, data) do
    send_request(%{data | attempt: 0})
  end

  def handle_event(:internal, {:run_tools, calls}, _state, data) do
    # Bound outside the closure, which would otherwise copy `data` and its log into the
    # task.
    %__MODULE__{tool_context: tool_context, tools: tools, tool_timeout: tool_timeout} = data
    runner_opts = [tools: tools] ++ if(tool_timeout, do: [timeout: tool_timeout], else: [])

    task =
      Task.Supervisor.async_nolink(foreground_task_sup(data), fn ->
        Runner.run(calls, tool_context, runner_opts)
      end)

    {:next_state, :executing_tools, %{data | foreground_task: task, tool_calls: calls}}
  end

  # Bound outside the closure, as for `:run_tools`.
  def handle_event(:internal, :compact, _state, data) do
    entries = State.context(data.core).entries
    compactor = State.compactor(data.core)
    model = State.model(data.core)
    env = Context.env(data.tool_context)

    task =
      Task.Supervisor.async_nolink(foreground_task_sup(data), fn ->
        Compactor.compact(compactor, entries, model, env)
      end)

    {:next_state, :compacting, %{data | foreground_task: task}}
  end

  # Every turn ends in exactly one of these, whichever path it took.
  def handle_event(:internal, {:halt, reason}, _state, data) do
    notify(data, {:turn_end, reason})
    Telemetry.turn_stopped(key(data), data.turn_started_at, reason)

    release(%{data | turn_started_at: nil})
  end

  # The same request goes out again. The core hears nothing.
  def handle_event(:state_timeout, :retry, :backing_off, data), do: send_request(data)

  def handle_event(
        :info,
        {:pea, ref, event},
        :streaming,
        %__MODULE__{stream: %Stream{ref: ref}} = data
      ) do
    notify(data, event)

    fold(data, event, &received/2)
  end

  # After an interrupt. Subscribers see every event. The terminal event ends the turn
  # whatever its stop reason, and the log records the message as it arrived.
  def handle_event(
        :info,
        {:pea, ref, event},
        :cancelling,
        %__MODULE__{stream: %Stream{ref: ref}} = data
      ) do
    notify(data, event)

    fold(data, event, &interrupted/2)
  end

  # Only a call still in the batch sends output. `{:emit, _}` jumps the mailbox, so
  # without the check a chunk could follow its own call's result.
  def handle_event(:info, {:pea_tool, id, {:output, chunk}}, :executing_tools, data) do
    if running?(data, id), do: notify(data, {:tool_output, id, chunk})

    :keep_state_and_data
  end

  # A chunk that outlived its batch. There is no general `:info` catch-all, so an unknown
  # message crashes with its name.
  def handle_event(:info, {:pea_tool, _id, _payload}, _state, _data), do: :keep_state_and_data

  # A task's first message. Nothing it sends can arrive before this one.
  def handle_event(:info, {:pea_task, id, {:started, pid, description}}, _state, data) do
    %{kind: kind, summary: summary} = description

    task = %{
      pid: pid,
      monitor: Process.monitor(pid),
      kind: kind,
      started_at: Telemetry.task_started(key(data), id, kind)
    }

    notify(data, {:task_started, id, %{kind: kind, summary: summary}})

    {:keep_state, %{data | background_tasks: Map.put(data.background_tasks, id, task)}}
  end

  # A task's last message. The `:DOWN` that follows is flushed. A task that stopped
  # before this session monitored it would otherwise read as `:noproc`.
  def handle_event(
        :info,
        {:pea_task, id, {:stopped, reason}},
        state,
        %__MODULE__{background_tasks: tasks} = data
      )
      when is_map_key(tasks, id) do
    task = Map.fetch!(tasks, id)
    Process.demonitor(task.monitor, [:flush])

    task_down(data, state, id, task, reason)
  end

  # From a recorded task. A task reported stopped is no longer recorded.
  def handle_event(
        :info,
        {:pea_task, id, payload},
        state,
        %__MODULE__{background_tasks: tasks} = data
      )
      when is_map_key(tasks, id) do
    task_said(data, state, id, payload)
  end

  def handle_event(:info, {:pea_task, _id, _payload}, _state, _data), do: :keep_state_and_data

  # The batch, whole and in call order.
  def handle_event(
        :info,
        {ref, results},
        :executing_tools,
        %__MODULE__{foreground_task: %Task{ref: ref}} = data
      ) do
    Process.demonitor(ref, [:flush])

    step(idle(data), {:tool_results, results})
  end

  # The batch task died. Every call gets an error result, so each tool call in the log
  # has an answer, and the turn continues. The calls die with it.
  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        :executing_tools,
        %__MODULE__{foreground_task: %Task{ref: ref}, tool_calls: calls} = data
      ) do
    # The only trace of the death. The results look like tools that failed.
    Telemetry.tools_died(key(data), calls, reason)

    step(idle(data), {:tool_results, Runner.unanswered(calls, reason)})
  end

  # The compaction's result.
  def handle_event(
        :info,
        {ref, result},
        :compacting,
        %__MODULE__{foreground_task: %Task{ref: ref}} = data
      ) do
    Process.demonitor(ref, [:flush])

    compacted(data, result)
  end

  # A compaction task that died, as the error `Pea.API.Stream.crashed/1` gives a call.
  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        :compacting,
        %__MODULE__{foreground_task: %Task{ref: ref}} = data
      ) do
    error = Error.new(:crash, message: "the compacting call died", detail: %{reason: reason})

    compacted(data, {:error, error})
  end

  # The generation died without a terminal event. A request that ended properly was
  # already demonitored.
  def handle_event(
        :info,
        {:DOWN, monitor, :process, _pid, reason},
        :streaming,
        %__MODULE__{stream: %Stream{monitor: monitor}} = data
      ) do
    message = refused(Stream.crashed(reason))
    received(call_ended(data, message), message)
  end

  # A cancel raced the request into crashing. The interruption records the crash, and
  # nothing is retried.
  def handle_event(
        :info,
        {:DOWN, monitor, :process, _pid, reason},
        :cancelling,
        %__MODULE__{stream: %Stream{monitor: monitor}} = data
      ) do
    message = refused(Stream.crashed(reason))
    interrupted(call_ended(data, message), message)
  end

  # A background task killed outright, so it never sent `:stopped`. A stray `:DOWN`
  # from a retired request or batch lands here too.
  def handle_event(:info, {:DOWN, monitor, :process, _pid, reason}, state, data) do
    case Enum.find(data.background_tasks, fn {_id, task} -> task.monitor == monitor end) do
      {id, task} -> task_down(data, state, id, task, reason)
      nil -> :keep_state_and_data
    end
  end

  # Exits are trapped for the supervisor's stop only. `gen_statem` serves that one. Any
  # other abnormal exit signal stops the session.
  def handle_event(:info, {:EXIT, _pid, :normal}, _state, _data), do: :keep_state_and_data
  def handle_event(:info, {:EXIT, _pid, reason}, _state, _data), do: {:stop, reason}

  # Both terminal events carry the complete message. `next` is what the current state
  # does with it.
  defp fold(data, {:message_end, _stop_reason, message}, next), do: finish(data, message, next)
  defp fold(data, {:error, _kind, message, _error}, next), do: finish(data, message, next)
  defp fold(_data, _event, _next), do: :keep_state_and_data

  # The request exits `:normal` after its terminal event. Its `:DOWN` is flushed here.
  defp finish(%__MODULE__{stream: stream} = data, message, next) do
    Stream.demonitor(stream)

    next.(call_ended(data, message), message)
  end

  # Every way a call that went out ends: its terminal event or its process dying.
  defp call_ended(%__MODULE__{core: core} = data, %Message.Assistant{} = message) do
    Telemetry.call_stopped(
      key(data),
      data.call_started_at,
      State.model(core),
      data.attempt + 1,
      message
    )

    %{data | stream: nil, call_started_at: nil}
  end

  # The generation the user abandoned, however it ended.
  defp interrupted(%__MODULE__{} = data, message) do
    interrupted(data, message, [])
  end

  # Every interrupt ends here.
  defp interrupted(%__MODULE__{} = data, message, results) do
    step(data, {:interrupted, message, results})
  end

  # Every way a wanted generation ends lands here: its terminal event, its process
  # dying, and a request refused before it went out. A failure the policy retries
  # never reaches the core, so the log holds nothing of the retried attempts.
  defp received(
         %__MODULE__{} = data,
         %Message.Assistant{stop_reason: :error, error: %Error{} = error} = message
       ) do
    attempt = data.attempt + 1

    case Pea.Retry.next(data.retry_policy, attempt, error) do
      {:retry, wait} -> back_off(data, attempt, wait, error)
      :give_up -> step(data, {:model_result, message})
    end
  end

  defp received(%__MODULE__{} = data, %Message.Assistant{} = message) do
    step(data, {:model_result, message})
  end

  # `data.turn_started_at` is left alone: the turn's span covers every wait in it.
  defp back_off(%__MODULE__{} = data, attempt, wait, %Error{} = error) do
    notify(data, {:retrying, attempt, wait})
    Telemetry.call_retried(key(data), attempt, wait, error)

    {:next_state, :backing_off, %{data | attempt: attempt}, [{:state_timeout, wait, :retry}]}
  end

  # `API.stream/2` sends events to this process. The request stops when its owner dies,
  # so a crashed session leaves no generation running. Nothing steps the core between a
  # `:call_model` and its retries, so a retry sends the request that failed.
  defp send_request(%__MODULE__{core: core} = data) do
    context = Session.to_api_context(State.context(core), :continuation)

    model = State.model(core)

    case API.stream(context, model) do
      {:ok, stream} ->
        started_at = Telemetry.call_started(key(data), model, data.attempt + 1)
        {:next_state, :streaming, %{data | stream: stream, call_started_at: started_at}}

      {:error, error} ->
        received(data, refused(error))
    end
  end

  # The core decides what the turn does with any compaction result.
  defp compacted(%__MODULE__{} = data, result) do
    step(idle(data), {:compaction, result})
  end

  # Clears every field a foreground task leaves behind. Clearing `tool_calls` before the
  # results' `{:emit, _}` keeps a late chunk from following its result.
  defp idle(%__MODULE__{} = data), do: %{data | foreground_task: nil, tool_calls: []}

  # Whether `id` is in the outstanding batch.
  defp running?(%__MODULE__{tool_calls: calls}, id) do
    Enum.any?(calls, &(&1.id == id))
  end

  # A rejected append crashes the session. The session supervisor restarts it, and it
  # reads its log back. A taken seq means another process writes this session.
  defp persist!(%__MODULE__{} = data, [_ | _] = entries) do
    case Storage.append(data.storage, entries) do
      :ok ->
        :ok

      # `:shutdown`, so a `:transient` child is not restarted into the same race.
      {:error, {:seq_taken, key}} ->
        exit({:shutdown, {:seq_taken, key}})

      {:error, reason} ->
        raise "a session could not append #{length(entries)} entries to its store, and " <>
                "its log is now behind what it has done: #{inspect(reason)}"
    end
  end

  # The turn clock lives in the data. `:resume` can start a turn, and the halt reads the
  # clock wherever it comes from.
  defp started(%__MODULE__{} = data) do
    notify(data, :turn_start)

    %{data | turn_started_at: Telemetry.turn_started(key(data))}
  end

  # An input in `:idle` starts a turn and its clock.
  defp arrived(input, :idle, data), do: step(started(data), input)

  # Nothing is in flight during a wait. The input goes into the log now, after anything
  # queued, and the core plans the next call. Leaving `:backing_off` cancels the timer.
  defp arrived(input, :backing_off, data) do
    if data.queued_messages != [], do: notify(data, {:queued_messages, []})
    {data, effects} = drained(queue(data, input))

    carry_out(data, effects)
  end

  # Mid-turn. Queued, oldest first, with no cap.
  defp arrived(input, _state, data) do
    data = queue(data, input)
    notify(data, {:queued_messages, data.queued_messages})

    {:keep_state, data}
  end

  # Everything queued starts the next turn in one step. Re-entered as casts, the second
  # message would wait for the first one's whole generation.
  defp release(%__MODULE__{queued_messages: []} = data), do: {:next_state, :idle, data}

  defp release(%__MODULE__{queued_messages: [_ | _]} = data) do
    data = started(data)
    notify(data, {:queued_messages, []})
    {data, effects} = drained(data)

    {:next_state, :idle, data, Enum.map(effects, &{:next_event, :internal, &1})}
  end

  # Appended at the tail, so the list is oldest-first.
  defp queue(%__MODULE__{queued_messages: queued} = data, input),
    do: %{data | queued_messages: queued ++ [input]}

  # Every queued input through the core in one step, oldest first. The plan comes back
  # to `carry_out/2` with nothing queued.
  defp drained(%__MODULE__{queued_messages: []} = data), do: {data, []}

  defp drained(%__MODULE__{queued_messages: queued} = data) do
    Telemetry.steering_released(key(data), length(queued))

    {effects, core} = Core.step(data.core, {:queued, queued})

    {%{data | core: core, queued_messages: []}, effects}
  end

  # A steer keeps the queue for `release/1`. A stop drops it, so the interrupt leaves the
  # session idle with the log ending on the interruption.
  defp settled(%__MODULE__{} = data, :steer), do: data
  defp settled(%__MODULE__{queued_messages: []} = data, :stop), do: data

  defp settled(%__MODULE__{} = data, :stop) do
    notify(data, {:queued_messages, []})

    %{data | queued_messages: []}
  end

  defp task_said(%__MODULE__{} = data, _state, id, {:log, chunk}) do
    notify(data, {:task_output, id, chunk})

    :keep_state_and_data
  end

  defp task_said(%__MODULE__{} = data, state, id, {:notify, content}) do
    task_notification(data, state, id, content)
  end

  defp task_said(%__MODULE__{} = data, _state, _id, {:event, event}) do
    Subscribers.dispatch(key(data), event)

    :keep_state_and_data
  end

  # Subscribers hear every exit. A crash also reaches the model as a notification.
  defp task_down(%__MODULE__{} = data, state, id, task, reason) do
    data = forget_task(data, id, task, reason)

    if quiet_exit?(reason) do
      {:keep_state, data}
    else
      content = "task #{id} (#{task.kind}) crashed: #{inspect(reason)}"

      task_notification(data, state, id, [Content.text(content)])
    end
  end

  # A notification from a task, as the model reads its source.
  defp task_notification(%__MODULE__{} = data, state, id, content) do
    arrived({:notification, "task:" <> id, content}, state, data)
  end

  defp quiet_exit?(:normal), do: true
  defp quiet_exit?(:shutdown), do: true
  defp quiet_exit?({:shutdown, _reason}), do: true
  defp quiet_exit?(_reason), do: false

  defp forget_task(%__MODULE__{} = data, id, task, reason) do
    Telemetry.task_stopped(key(data), id, task.kind, task.started_at, reason)
    notify(data, {:task_stopped, id, reason})

    %{data | background_tasks: Map.delete(data.background_tasks, id)}
  end

  defp step(%__MODULE__{} = data, input) do
    {effects, core} = Core.step(data.core, input)

    carry_out(%{data | core: core}, effects)
  end

  # `:gen_statem` runs internal events ahead of anything else in the mailbox.
  defp carry_out(%__MODULE__{} = data, effects) do
    {:keep_state, data, Enum.map(effects, &{:next_event, :internal, &1})}
  end

  # A request that never went out, as the empty failed message the core reads.
  defp refused(%Error{} = error) do
    Message.assistant([], stop_reason: :error, error: error)
  end

  defp notify(%__MODULE__{} = data, event) do
    Subscribers.dispatch(key(data), {:pea_session, key(data), event})
  end

  # The core holds the one copy of the session id.
  defp key(%__MODULE__{core: core}), do: State.session_id(core)

  # A sibling under the session supervisor, started before this process.
  defp foreground_task_sup(data), do: Registry.via({:foreground_task, key(data)})
end
