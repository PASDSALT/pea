defmodule Pea.Core.State do
  @moduledoc """
  Opaque session state passed through `Pea.Core.step/2`.

  `t:t/0` holds the session configuration (`:session_id`, `:model`, `:system`,
  `:tools`, `:compactor`) and the ordered session log. Construct it with `new/1`
  and read or update it with the functions in this module:

      state =
        Pea.Core.State.new(
          session_id: "s1",
          model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 8192),
          system: "Be brief.",
          compactor: {Pea.Compactor.Summary, context_window: 200_000}
        )

      {effects, state} = Pea.Core.step(state, {:user_message, Pea.Message.user("hi")})
      Pea.Core.State.leaf(state)
  """

  alias Pea.API.ToolDecl
  alias Pea.Compactor
  alias Pea.Content
  alias Pea.Message
  alias Pea.Model
  alias Pea.Session
  alias Pea.Session.{Context, Entry}

  @enforce_keys [:session_id, :model]
  defstruct [
    :session_id,
    :model,
    :system,
    :compactor,
    tools: [],
    reversed: []
  ]

  @typedoc "Opaque session state for `Pea.Core`."
  @opaque t :: %__MODULE__{
            session_id: String.t(),
            model: Model.t(),
            system: String.t() | nil,
            compactor: Compactor.spec() | nil,
            tools: [ToolDecl.t()],
            reversed: [Entry.t()]
          }

  @doc """
  Creates a `t:t/0` struct for a session.

  Validates `:entries` with `Pea.Session.Log.validate!/1`. Raises `KeyError` if
  `:session_id` or `:model` is missing, `MatchError` if `:model` is not a
  `Pea.Model` struct, or `ArgumentError` if `:entries` are not in contiguous
  `:seq` order starting at `0`.

  ## Options

    * `:session_id` - (required) session identifier string.
    * `:model` - (required) `t:Pea.Model.t/0` for the session.
    * `:system` - system prompt string. Defaults to `nil`.
    * `:tools` - list of `t:Pea.API.ToolDecl.t/0` structs. Defaults to `[]`.
    * `:entries` - existing log of `t:Pea.Session.Entry.t/0` structs in `:seq`
      order starting at `0`. Defaults to `[]`.
    * `:compactor` - `t:Pea.Compactor.spec/0` or `nil`. Defaults to `nil`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> {Pea.Core.State.session_id(state), Pea.Core.State.leaf(state)}
      {"s1", nil}

  With existing log entries:

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", entries: [entry], model: model)
      iex> Pea.Core.State.leaf(state) == entry
      true
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    %Model{} = model = Keyword.fetch!(opts, :model)

    %__MODULE__{
      session_id: Keyword.fetch!(opts, :session_id),
      model: model,
      system: Keyword.get(opts, :system),
      compactor: Keyword.get(opts, :compactor),
      tools: Keyword.get(opts, :tools, []),
      reversed: opts |> Keyword.get(:entries, []) |> Session.Log.validate!() |> Enum.reverse()
    }
  end

  @doc """
  Returns the session identifier from `state`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.session_id()
      "s1"
  """
  @spec session_id(t()) :: String.t()
  def session_id(%__MODULE__{} = state), do: state.session_id

  @doc """
  Returns all log entries in `state` in `:seq` order.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.entries()
      []
  """
  @spec entries(t()) :: [Entry.t()]
  def entries(%__MODULE__{} = state), do: Enum.reverse(state.reversed)

  @doc """
  Returns `t:Pea.Content.ToolCall.t/0` blocks from non-failed assistant messages
  in `state` that have no matching `Pea.Session.Entry.ToolResult`, in log order.

  Assistant messages where `Pea.Message.failed?/1` is `true` are ignored.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.outstanding_tool_calls()
      []

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> call = Pea.Content.tool_call("c1", "ls", %{})
      iex> reply = Pea.Message.assistant([call], stop_reason: :tool_use)
      iex> entry = Pea.Session.Entry.assistant_message(session_id: "s1", message: reply)
      iex> Pea.Core.State.new(session_id: "s1", entries: [entry], model: model)
      ...> |> Pea.Core.State.outstanding_tool_calls()
      [call]
  """
  @spec outstanding_tool_calls(t()) :: [Content.ToolCall.t()]
  def outstanding_tool_calls(%__MODULE__{} = state) do
    unanswered_tool_calls(state, &executable_tool_calls/1)
  end

  @doc """
  Returns tool calls approved for execution by a `:tool_use` assistant message.

  Other stop reasons return an empty list.

  ## Examples

      iex> message = Pea.Message.assistant([Pea.Content.tool_call("c1", "read")])
      iex> Pea.Core.State.executable_tool_calls(message)
      []
  """
  @spec executable_tool_calls(Message.Assistant.t()) :: [Content.ToolCall.t()]
  def executable_tool_calls(%Message.Assistant{stop_reason: :tool_use} = message),
    do: Message.tool_calls(message)

  def executable_tool_calls(%Message.Assistant{}), do: []

  @doc """
  Returns unanswered calls from non-failed assistant messages for interruption cleanup.

  Includes calls in partially streamed messages, in log order.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model)
      ...> |> Pea.Core.State.cancellable_tool_calls()
      []
  """
  @spec cancellable_tool_calls(t()) :: [Content.ToolCall.t()]
  def cancellable_tool_calls(%__MODULE__{} = state) do
    unanswered_tool_calls(state, fn message ->
      if Message.failed?(message), do: [], else: Message.tool_calls(message)
    end)
  end

  defp unanswered_tool_calls(%__MODULE__{reversed: reversed}, select_calls) do
    {calls, _answered} =
      Enum.reduce(reversed, {[], MapSet.new()}, fn
        %Entry.ToolResult{} = entry, {calls, answered} ->
          {calls, MapSet.put(answered, entry.tool_call_id)}

        %Entry.AssistantMessage{message: message}, {calls, answered} ->
          unanswered = Enum.reject(select_calls.(message), &MapSet.member?(answered, &1.id))
          {unanswered ++ calls, answered}

        _other, acc ->
          acc
      end)

    calls
  end

  @doc """
  Returns the most recently appended entry in `state`, or `nil` when the log is
  empty.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.leaf()
      nil
  """
  @spec leaf(t()) :: Entry.t() | nil
  def leaf(%__MODULE__{reversed: []}), do: nil
  def leaf(%__MODULE__{reversed: [leaf | _]}), do: leaf

  @doc """
  Returns the `t:Pea.Compactor.spec/0` configured on `state`, or `nil`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.compactor()
      nil

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(session_id: "s1", compactor: Pea.Compactor.Summary, model: model)
      ...> |> Pea.Core.State.compactor()
      Pea.Compactor.Summary

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Core.State.new(
      ...>   session_id: "s1",
      ...>   compactor: {Pea.Compactor.Summary, context_window: 4096},
      ...>   model: model
      ...> )
      ...> |> Pea.Core.State.compactor()
      {Pea.Compactor.Summary, [context_window: 4096]}
  """
  @spec compactor(t()) :: Compactor.spec() | nil
  def compactor(%__MODULE__{} = state), do: state.compactor

  @doc """
  Returns whether `context` should be compacted before the next model call.

  Returns `false` when `compactor(state)` is `nil`; otherwise delegates to
  `Pea.Compactor.should_compact?/3` with `state`'s compactor, `context`, and
  `model(state)`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> state = Pea.Core.State.new(session_id: "s1", entries: [entry], model: model)
      iex> Pea.Core.State.should_compact?(state, Pea.Core.State.context(state))
      false

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> reply = Pea.Message.assistant([Pea.Content.text("ok")], usage: Pea.Usage.new(input: 4_000))
      iex> entry = Pea.Session.Entry.assistant_message(session_id: "s1", message: reply)
      iex> state =
      ...>   Pea.Core.State.new(
      ...>     session_id: "s1",
      ...>     entries: [entry],
      ...>     model: model,
      ...>     compactor: {Pea.Compactor.Summary, context_window: 1_000}
      ...>   )
      iex> Pea.Core.State.should_compact?(state, Pea.Core.State.context(state))
      true
  """
  @spec should_compact?(t(), Context.t()) :: boolean()
  def should_compact?(%__MODULE__{compactor: nil}, %Context{}), do: false

  def should_compact?(%__MODULE__{compactor: compactor, model: model}, %Context{} = context) do
    Compactor.should_compact?(compactor, context, model)
  end

  @doc """
  Returns the session's `t:Pea.Model.t/0`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> Pea.Core.State.model(state).id
      "qwen3-8b"
  """
  @spec model(t()) :: Model.t()
  def model(%__MODULE__{} = state), do: state.model

  @doc """
  Computes the active `t:Pea.Session.Context.t/0` for `state` using
  `Pea.Session.context/2`.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> context =
      ...>   Pea.Core.State.new(
      ...>     session_id: "s1", entries: [entry], system: "Be brief.", model: model
      ...>   )
      ...>   |> Pea.Core.State.context()
      iex> {context.system, Enum.map(context.entries, & &1.type)}
      {"Be brief.", [:user_message]}
  """
  @spec context(t()) :: Context.t()
  def context(%__MODULE__{} = state) do
    Session.context(entries(state),
      session_id: state.session_id,
      system: state.system,
      tools: state.tools
    )
  end

  @doc """
  Appends `entry` to the end of `state`'s log.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model) |> Pea.Core.State.append(entry)
      iex> Pea.Core.State.leaf(state) == entry
      true
  """
  @spec append(t(), Entry.t()) :: t()
  def append(%__MODULE__{} = state, entry), do: %{state | reversed: [entry | state.reversed]}
end
