defmodule Pea.BackgroundTask.Agent do
  # Set before the moduledoc so the default it quotes is the one the code reads.
  @progress_interval 100

  @moduledoc """
  Runs a child session as a background task.

  `Pea.Tool.Agent` starts one. `init/2` takes `{prompt, opts}`, where `opts` are
  passed to `Pea.start_session/1` for the child session:

    * `:model`, `:root`, `:storage`, and `:retry` default to the parent
      session's values.
    * Other session options (such as `:system`, `:tools`, and `:compactor`) are
      not inherited unless passed in `opts`.
    * The child always shares the parent's env as `{:shared, env}`, overriding
      any `:env` in `opts`.
    * `Pea.Tool.Agent` is stripped from `:tools` (with a warning) so child
      sessions cannot spawn further subagents.

  The child starts with a new session id, the task process as its subscriber,
  and `prompt` sent as its first user message.

  Events from the child session are forwarded to the parent's subscribers as
  `{:pea_session, child_id, event}`. Streamed text deltas are flushed as
  `{:task_output, id, chunk}` at most once every #{@progress_interval} ms and
  kept in the task's output ring for `"logs"`. When a turn ends, the task
  flushes any buffered text, sends a notification with the child's final
  assistant message (or error), and remains running to accept `"send"` actions.
  Stopping the task stops the child session.

      {:ok, "tk3f9a", [{"send", _}, {"stop", _}, {"logs", _}]} =
        Pea.BackgroundTask.start(context, Pea.BackgroundTask.Agent, {"Find the tests.", []})

  `describe/1` adds `(working)` to the summary while the child is in a turn,
  and `(idle)` between turns.

      {:ok, %{kind: "agent", summary: "Find the tests. (working)"}} =
        Pea.BackgroundTask.describe(pid)

  ## Actions

    * `"send"` - takes `"message"` (non-empty string) and sends it to the child
      session as a user message, steering a running turn or starting a new one.

  See [How to run a subagent](how-to-run-a-subagent.md).
  """

  @behaviour Pea.BackgroundTask

  require Logger

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.Context
  alias Pea.Core.Effect
  alias Pea.Error
  alias Pea.Message
  alias Pea.Session.Entry

  @inherited [:model, :root, :storage, :retry, :tool_timeout]

  @impl Pea.BackgroundTask
  def init({prompt, opts}, %Context{} = context) when is_binary(prompt) and is_list(opts) do
    session_id = Pea.Session.new_id()

    child_opts =
      context.session_opts
      |> Keyword.take(@inherited)
      |> Keyword.merge(opts)
      |> without_agent(context)
      |> shared(context)
      |> Keyword.put(:session_id, session_id)

    start(child_opts, prompt, "agent #{session_id}", BackgroundTask.summary(prompt))
  end

  # A child runs no agents of its own: the tree is one level deep. An absent `:tools`
  # stays absent, and a malformed entry passes through to the session's own refusal.
  defp without_agent(opts, %Context{task_id: task_id}) do
    Keyword.replace_lazy(opts, :tools, fn tools ->
      if Enum.any?(tools, &agent_tool?/1) do
        Logger.warning("task #{task_id}: dropped Pea.Tool.Agent from the child's tools")
        Enum.reject(tools, &agent_tool?/1)
      else
        tools
      end
    end)
  end

  # The child runs its commands where the parent's do, and can't swap the parent's out.
  defp shared(opts, %Context{env: nil}), do: opts
  defp shared(opts, %Context{env: env}), do: Keyword.put(opts, :env, {:shared, env})

  defp agent_tool?(Pea.Tool.Agent), do: true
  defp agent_tool?({Pea.Tool.Agent, opts}) when is_list(opts), do: true
  defp agent_tool?(_tool), do: false

  defp start(opts, prompt, name, summary) do
    with {:ok, child} <- Pea.start_session(opts) do
      monitor = Process.monitor(Pea.whereis(child))
      :ok = Pea.send(child, prompt)

      {:ok,
       %{
         child: child,
         monitor: monitor,
         name: name,
         summary: summary,
         working: true,
         last: nil,
         buffered: [],
         flush: nil
       }}
    end
  end

  @impl Pea.BackgroundTask
  def describe(%{summary: summary, working: true}),
    do: %{kind: "agent", summary: "#{summary} (working)"}

  def describe(%{summary: summary, working: false}),
    do: %{kind: "agent", summary: "#{summary} (idle)"}

  @impl Pea.BackgroundTask
  def actions(_state) do
    [{"send", "Send args.message to the agent. Steers it or starts its next turn."}]
  end

  @impl Pea.BackgroundTask
  def handle_action("send", %{"message" => message}, state)
      when is_binary(message) and message != "" do
    case Pea.send(state.child, message) do
      :ok ->
        {:reply, {:ok, "sent to #{state.name}"}, %{state | working: true}, []}

      {:error, :not_found} ->
        {chunk, state} = flushed(state)

        {:stop, {:error, "the agent's session is gone"}, state, log(chunk)}
    end
  end

  def handle_action("send", _args, state) do
    {:reply, {:error, ~s("message" must be a non-empty string)}, state, []}
  end

  @impl Pea.BackgroundTask
  def handle_info({:pea_session, child, event}, %{child: child} = state) do
    {state, effects} = seen(state, event)

    {:noreply, state, [{:event, {:pea_session, child, event}} | effects]}
  end

  def handle_info(:flush, state) do
    {chunk, state} = flushed(%{state | flush: nil})

    {:noreply, state, log(chunk)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state) do
    {chunk, state} = flushed(state)

    {:stop, {:agent_session_down, reason}, %{state | monitor: nil}, log(chunk)}
  end

  def handle_info(_other, state), do: {:noreply, state, []}

  @impl Pea.BackgroundTask
  def terminate(_reason, %{child: child, monitor: monitor}) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    _stopped = Pea.stop_session(child)

    :ok
  end

  defp seen(state, {:text_delta, _index, delta}) do
    {%{state | buffered: [delta | state.buffered]} |> scheduled(), []}
  end

  defp seen(state, :turn_start), do: {%{state | working: true}, []}

  defp seen(state, {:entries, entries}) do
    case Enum.reverse(entries) |> Enum.find(&match?(%Entry.AssistantMessage{}, &1)) do
      %Entry.AssistantMessage{message: message} -> {%{state | last: message}, []}
      nil -> {state, []}
    end
  end

  # The text goes out ahead of the report, so the ring is whole when the parent reads it.
  defp seen(state, {:turn_end, reason}) do
    {chunk, state} = flushed(%{state | working: false})

    {state, log(chunk) ++ [{:notify, report(state, reason)}]}
  end

  defp seen(state, _event), do: {state, []}

  # One timer at a time, so a chatty child is reported ten times a second and no more.
  defp scheduled(%{flush: nil} = state) do
    %{state | flush: Process.send_after(self(), :flush, @progress_interval)}
  end

  defp scheduled(state), do: state

  defp flushed(%{buffered: []} = state), do: {"", state}

  defp flushed(state) do
    {IO.iodata_to_binary(Enum.reverse(state.buffered)), %{state | buffered: []}}
  end

  defp log(""), do: []
  defp log(chunk), do: [{:log, chunk}]

  # What the parent reads when the child's turn ends: the child's last words, or why
  # there are none.
  @spec report(map(), Effect.halt_reason()) :: String.t()
  defp report(state, {:error, %Error{} = error}) do
    "#{state.name} failed: #{error.message}"
  end

  defp report(state, reason) do
    "#{state.name} finished (#{reason}):\n" <> last_words(state)
  end

  defp last_words(%{last: nil}), do: "(no reply)"

  defp last_words(%{last: %Message.Assistant{} = message}) do
    case Message.text(message) do
      "" -> "(no text in the reply)"
      text -> text
    end
  end
end
