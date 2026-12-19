defmodule Pea.Test.BackgroundTasks do
  @moduledoc """
  Managers for the tests that need a background task and no real work behind it.
  """

  alias Pea.BackgroundTask
  alias Pea.Tool.Context

  defmodule Echo do
    @moduledoc """
    Echoes what it is sent, and stops or crashes on request.

    `init/2` takes a keyword list. `:reporter` is a pid told about the lifecycle, so a
    test can see the context the task was started with and the reason it stopped
    with. `:fail` makes `init/2` refuse with that reason. `:block` is a pid sent
    `{:task_blocking, task}`, after which `init/2` waits for `:task_go` before it
    returns, so a test can hold a start where it wants it. `:say` is text the task
    prints as soon as it is running.

    Actions: `send` echoes `"text"` back and prints it. `finish` replies, sends a
    notification, and then exits `:normal` from its own mailbox. A `:crash` message
    raises inside `handle_info/2`, `{:event, event}` forwards `event` upward, and
    `{:notify_logs, content}` sends `content` as a notification with the last output.
    """

    @behaviour Pea.BackgroundTask

    @impl Pea.BackgroundTask
    def init(opts, context) do
      case Keyword.fetch(opts, :fail) do
        {:ok, reason} ->
          {:error, reason}

        :error ->
          reporter = Keyword.get(opts, :reporter)
          if reporter, do: send(reporter, {:task_init, context})
          blocked(Keyword.get(opts, :block))
          if text = Keyword.get(opts, :say), do: send(self(), {:say, text})

          {:ok, %{reporter: reporter, context: context, sent: 0}}
      end
    end

    defp blocked(nil), do: :ok

    defp blocked(pid) do
      send(pid, {:task_blocking, self()})

      receive do
        :task_go -> :ok
      end
    end

    @impl Pea.BackgroundTask
    def describe(state), do: %{kind: "echo", summary: "echoed #{state.sent} messages"}

    @impl Pea.BackgroundTask
    def actions(_state) do
      [
        {"send", "Echo the text back and print it. Takes text."},
        {"finish", "Send a notification and stop."}
      ]
    end

    @impl Pea.BackgroundTask
    def handle_action("send", %{"text" => text}, state) when is_binary(text) do
      {:reply, {:ok, "echo: #{text}"}, %{state | sent: state.sent + 1}, [{:log, text <> "\n"}]}
    end

    def handle_action("send", _args, state) do
      {:reply, {:error, ~s("text" must be a string)}, state, []}
    end

    def handle_action("finish", _args, state) do
      send(self(), :finish)

      {:reply, {:ok, "finishing"}, state, [{:notify, "echo finished after #{state.sent}"}]}
    end

    @impl Pea.BackgroundTask
    def handle_info(:finish, state), do: {:stop, :normal, state}
    def handle_info(:crash, _state), do: raise("echo crashed on purpose")
    def handle_info({:event, event}, state), do: {:noreply, state, [{:event, event}]}
    def handle_info({:say, text}, state), do: {:noreply, state, [{:log, text}]}

    def handle_info({:notify_logs, content}, state),
      do: {:noreply, state, [{:notify, content, :logs}]}

    def handle_info(_other, state), do: {:noreply, state, []}

    @impl Pea.BackgroundTask
    def terminate(reason, %{reporter: reporter}) do
      if reporter, do: send(reporter, {:task_terminated, reason})
    end
  end

  @doc """
  Starts `module` under the session at `pid`, as a tool running in it would.
  """
  @spec start(pid(), module(), term(), String.t() | nil, keyword()) ::
          {:ok, String.t(), [BackgroundTask.action()]} | {:error, term()}
  def start(pid, module, arg, tool_call_id, opts \\ []) do
    session_id = Pea.Runtime.Registry.id_of(pid)
    context = Context.new(session: pid, session_id: session_id, tool_call_id: tool_call_id)

    BackgroundTask.start(context, module, arg, opts)
  end
end
