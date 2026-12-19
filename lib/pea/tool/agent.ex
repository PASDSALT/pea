defmodule Pea.Tool.Agent do
  @name "agent"

  @options [
    types: [
      type: {:map, :string, :keyword_list},
      default: %{"default" => []},
      doc:
        "Map of agent type names to child session keyword options (see " <>
          "`Pea.BackgroundTask.Agent`), plus an optional `:description` string " <>
          "included in the `\"type\"` parameter's schema description."
    ]
  ]

  @moduledoc """
  Starts a `Pea.BackgroundTask.Agent` with a prompt.

  Takes a `"prompt"` and an optional `"type"` (defaulting to `"default"`), looks
  up the child session options under `:types`, and starts a
  `Pea.BackgroundTask.Agent`. Returns the new task's id and available actions;
  when the child's turn ends, its final assistant message is delivered to the
  parent session as a notification. See
  [How to run a subagent](how-to-run-a-subagent.md).

  ## Options

      {Pea.Tool.Agent,
       types: %{
         "default" => [description: "A general assistant.", tools: [Pea.Tool.Read]],
         "explore" => [
           description: "Reads code and reports what it found.",
           system: "Read. Never write.",
           tools: [Pea.Tool.Read, Pea.Tool.Bash]
         ]
       }}

  #{NimbleOptions.docs(@options)}

  ## Examples

      Pea.Tool.Agent.execute(%{"prompt" => "Find the tests.", "type" => "explore"}, context)
      #=> {:ok, "Started background task tk3f9a (agent: explore).\\nActions: send, stop, logs. Use manage_task. The agent's report arrives as a notification."}
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.BackgroundTask
  alias Pea.Tool.Context

  @description """
  Start an agent of your own: a separate session that works on the prompt while you \
  carry on. Give it a complete, self-contained prompt, since it sees nothing of this \
  conversation. Its report arrives as a notification when it finishes, so do not poll \
  for it. Use manage_task to send it more instructions or to stop it.\
  """

  @impl Pea.Tool
  def spec(opts) do
    types = types(opts)
    names = names(types)

    ToolDecl.new(@name, String.trim(@description), %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "What the agent should do, in full. It starts with no context."
        },
        "type" => %{
          "type" => "string",
          "enum" => names,
          "description" => "The kind of agent. " <> describe_types(types, names)
        }
      },
      "required" => ["prompt"]
    })
  end

  @impl Pea.Tool
  def options, do: @options

  @doc "Returns `:parallel`."
  @impl Pea.Tool
  def execution_mode, do: :parallel

  @doc """
  Starts a `Pea.BackgroundTask.Agent` for `"prompt"` and `"type"` (defaulting to
  `"default"`) and returns `{:ok, text}` with the task's id and actions.

  Returns `{:error, message}` if `context` has no session, if `"type"` is not in
  `:types`, or if the child session fails to start.
  """
  @impl Pea.Tool
  def execute(arguments, %Context{} = context) do
    types = types(context.opts)

    prompt = Map.fetch!(arguments, "prompt")

    with {:ok, type} <- type(arguments, types),
         {:ok, id, actions} <- start(context, prompt, type, types) do
      {:ok, started(id, type, actions)}
    else
      {:error, reason} -> {:error, "#{@name}: " <> describe(reason)}
    end
  end

  defp types(opts), do: Keyword.get(opts, :types, %{"default" => []})

  # Put "default" first so it leads the enum description.
  defp names(types) do
    names = types |> Map.keys() |> Enum.sort()

    if "default" in names, do: ["default" | List.delete(names, "default")], else: names
  end

  defp describe_types(types, names) do
    Enum.map_join(names, " ", fn name ->
      case Keyword.get(types[name], :description) do
        nil -> "#{name}."
        description -> "#{name}: #{description}"
      end
    end)
  end

  # Argument validation checks the enum when "type" is given, but "type" is optional
  # and :types may not include "default".
  defp type(arguments, types) do
    case Map.get(arguments, "type", "default") do
      type when is_map_key(types, type) -> {:ok, type}
      type -> {:error, {:unknown_type, type, names(types)}}
    end
  end

  defp start(context, prompt, type, types) do
    preset = types |> Map.fetch!(type) |> Keyword.delete(:description)

    BackgroundTask.start(context, BackgroundTask.Agent, {prompt, preset})
  end

  defp started(id, type, actions) do
    "Started background task #{id} (agent: #{type}).\n" <>
      "Actions: #{BackgroundTask.action_names(actions)}. Use manage_task. " <>
      "The agent's report arrives as a notification."
  end

  defp describe({:unknown_type, type, names}) do
    "no agent type #{inspect(type)}. Types: #{Enum.join(names, ", ")}"
  end

  defp describe(:no_session), do: "an agent needs a session to run under, and this call has none"

  defp describe(%ArgumentError{message: message}), do: message

  defp describe(reason), do: "the agent could not be started: #{inspect(reason)}"
end
