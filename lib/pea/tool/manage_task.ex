defmodule Pea.Tool.ManageTask do
  @name "manage_task"
  @default_timeout 30_000
  @default_wait_timeout 120_000
  @wait_reserve 2_000

  @options [
    timeout: [
      type: :pos_integer,
      default: @default_timeout,
      doc: "Milliseconds to wait for a task to answer an action."
    ]
  ]

  @moduledoc """
  Performs an action on one of the session's running background tasks.

  Takes `"task"` (the task id), `"action"`, and optional `"args"` (a map,
  defaulting to `%{}`), and calls `Pea.BackgroundTask.action/4`. Every task
  supports `"stop"` and `"logs"` (which accepts `"tail_bytes"`); task-specific
  actions are defined by `c:Pea.BackgroundTask.actions/1`.

  ## Options

      {Pea.Tool.ManageTask, timeout: 5_000}

  #{NimbleOptions.docs(@options)}

  ## Examples

      Pea.Tool.ManageTask.execute(
        %{"task" => "t7qx2m", "action" => "logs", "args" => %{"tail_bytes" => 500}},
        context
      )
      #=> {:ok, "Listening on 0.0.0.0:3000\\n"}
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.BackgroundTask
  alias Pea.Tool.Context

  @description """
  Act on a background task: wait for it to finish, stop it, read its recent output \
  with logs, or take one of the actions it listed when it started. Tasks run until \
  they exit or you stop them. A task's exit, and anything else it has to report, \
  reaches you as a notification, so do not poll a task with logs or sleep — use \
  action "wait" to block until it exits, or end your turn and wait for its \
  notification. If you have lost track of which tasks are running, call list_tasks.\
  """

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(@name, String.trim(@description), %{
      "type" => "object",
      "properties" => %{
        "task" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "The task's id, such as t7qx2m."
        },
        "action" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "The action to take: wait, stop, logs, or one the task listed."
        },
        "args" => %{
          "type" => "object",
          "description" =>
            ~s|Optional action arguments as an object, e.g. {"tail_bytes": 2000} for logs | <>
              ~s|or {"timeout_ms": 60000} for wait. Keep "task" and "action" at the top level. Defaults to {}.|
        }
      },
      "required" => ["task", "action"],
      "additionalProperties" => false
    })
  end

  @impl Pea.Tool
  def options, do: @options

  @doc "Returns `:parallel`."
  @impl Pea.Tool
  def execution_mode, do: :parallel

  @doc """
  Runs `"action"` on task `"task"` with `"args"` (defaulting to `%{}`) and
  returns the task's `{:ok, text}` or `{:error, message}` reply.

  Returns `{:error, message}` if `context` has no session or if `"task"` is not
  running in the session (listing any running tasks in the error message).
  """
  @impl Pea.Tool
  def execute(arguments, %Context{} = context) do
    %{"task" => id, "action" => action} = arguments
    args = Map.get(arguments, "args", %{})

    with {:ok, session} <- session(context) do
      perform(session, id, action, args, context)
    else
      {:error, reason} -> {:error, "#{@name}: " <> describe(reason)}
    end
  end

  defp session(%Context{session: nil}), do: {:error, :no_session}
  defp session(%Context{session_id: session_id}), do: {:ok, session_id}

  defp perform(session_id, id, action, args, context) do
    timeout = action_timeout(action, context)

    case act(session_id, id, action, args, timeout) do
      {:error, :not_found} ->
        {:error, "#{@name}: " <> describe({:no_such_task, id, BackgroundTask.list(session_id)})}

      reply ->
        reply
    end
  end

  defp action_timeout("wait", %Context{deadline: nil}), do: @default_wait_timeout

  defp action_timeout("wait", %Context{deadline: deadline}) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 1)
    if remaining > @wait_reserve, do: remaining - @wait_reserve, else: max(div(remaining, 2), 1)
  end

  defp action_timeout(_action, context), do: Context.opt(context, :timeout, @default_timeout)

  defp act(session_id, id, action, args, timeout) do
    case BackgroundTask.whereis(session_id, id) do
      nil -> {:error, :not_found}
      task -> BackgroundTask.action(task, action, args, timeout)
    end
  end

  defp describe(:no_session), do: "there is no session to look for the task in"
  defp describe({:no_such_task, id, []}), do: "no such task: #{id}. No background tasks"

  defp describe({:no_such_task, id, tasks}) do
    "no such task: #{id}. Running: " <> Enum.map_join(tasks, ", ", &"#{&1.id} (#{&1.kind})")
  end
end
