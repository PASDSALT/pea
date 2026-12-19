defmodule Pea.Tool.ListTasks do
  @name "list_tasks"

  @moduledoc """
  Lists the session's running background tasks.

  Returns one line per running task with its id, kind, summary, and available
  actions, or `"no background tasks"` when none are running.

      Pea.Tool.ListTasks.execute(%{}, context)
      #=> {:ok, "t7qx2m (bash): rails server. Actions: stop, logs\ntk3f9a (agent): Find the tests. (idle). Actions: send, stop, logs"}
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.BackgroundTask
  alias Pea.Tool.Context

  @description """
  List the background tasks still running, with each one's id, what it is, and the \
  actions manage_task can take on it. Call it when you are unsure which tasks are \
  running, such as after your context was compacted.\
  """

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(@name, String.trim(@description), %{"type" => "object", "properties" => %{}})
  end

  @impl Pea.Tool
  def options, do: []

  @doc "Returns `:parallel`."
  @impl Pea.Tool
  def execution_mode, do: :parallel

  @doc """
  Returns `{:ok, text}` with one line per running task (or `"no background tasks"`),
  or `{:error, message}` if `context` has no session.
  """
  @impl Pea.Tool
  def execute(_arguments, %Context{session: nil}) do
    {:error, "#{@name}: there is no session to list the tasks of"}
  end

  def execute(_arguments, %Context{session_id: session_id}) do
    case BackgroundTask.list(session_id) do
      [] -> {:ok, "no background tasks"}
      tasks -> {:ok, Enum.map_join(tasks, "\n", &line/1)}
    end
  end

  defp line(%{id: id, kind: kind, summary: summary, actions: actions}) do
    "#{id} (#{kind}): #{summary}. Actions: #{BackgroundTask.action_names(actions)}"
  end
end
