defmodule Pea.Session do
  # Characters of a tool result's text kept under `:summarization`.
  @summary_result_chars 2_000

  @moduledoc """
  Computes active `Pea.Session.Context` from a session log and renders it into
  `Pea.API.Context`.

    * `Pea.Session.Log.order/1` sorts raw log entries into `:seq` order.
    * `context/2` applies compactions and removes unsendable entries to produce
      a `Pea.Session.Context`.
    * `to_api_context/2` renders a `Pea.Session.Context` into a
      `Pea.API.Context` for a model call.

  See [The session log and context](the-session-log-and-context.md).

      {:ok, entries} = Pea.Storage.read_session(storage, "s1")
      {:ok, ordered} = Pea.Session.Log.order(entries)

      api_context =
        ordered
        |> Pea.Session.context(system: "Be brief.", tools: [])
        |> Pea.Session.to_api_context()

      {:ok, message} = Pea.API.collect(api_context, model)
  """

  alias Pea.API
  alias Pea.Content
  alias Pea.Message
  alias Pea.Session.Context
  alias Pea.Session.Entry

  alias Pea.Session.Entry.{
    AssistantMessage,
    Compaction,
    Interruption,
    Notification,
    ToolResult,
    UserMessage
  }

  alias Pea.Session.Entry.Error, as: ErrorEntry

  @doc """
  Returns a new session id, a UUIDv4 string.

  ## Examples

      iex> {:ok, info} = Uniq.UUID.info(Pea.Session.new_id())
      iex> info.version
      4
  """
  @spec new_id() :: String.t()
  def new_id, do: Uniq.UUID.uuid4()

  @doc """
  Computes a `Pea.Session.Context` from an ordered list of
  `t:Pea.Session.Entry.t/0` structs.

  `context.entries` starts at the latest `Pea.Session.Entry.Compaction`, which
  replaces every entry before it. The following entries are then omitted:

    * `Pea.Session.Entry.AssistantMessage` entries where `Pea.Message.failed?/1`
      is `true`
    * `Pea.Session.Entry.ToolResult` entries whose `:tool_call_id` does not
      match a tool call on a surviving assistant message
    * `Pea.Session.Entry.Error` entries

  Raises `ArgumentError` when `entries` is empty and `:session_id` is not given,
  or when `entries` contain more than one `:session_id` and `:session_id` is not
  given.

  ## Options

    * `:session_id` - session identifier string. Inferred from `entries` when
      omitted; required when `entries` is `[]`.
    * `:system` - system prompt string. Defaults to `nil`.
    * `:tools` - list of `t:Pea.API.ToolDecl.t/0` structs. Defaults to `[]`.

  ## Examples

      iex> user = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> context = Pea.Session.context([user])
      iex> {context.session_id, length(context.entries)}
      {"s1", 1}

  A compaction replaces the entries before it:

      iex> old = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("old news"))
      iex> summary = Pea.Session.Entry.compaction(
      ...>   session_id: "s1", seq: 1, summary: "they said hello", strategy: "summary"
      ...> )
      iex> new = Pea.Session.Entry.user_message(session_id: "s1", seq: 2, message: Pea.Message.user("recent"))
      iex> Pea.Session.context([old, summary, new]).entries |> Enum.map(& &1.type)
      [:compaction, :user_message]

  A failed generation's partial message and its error entry are both dropped:

      iex> user = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> partial = Pea.Message.assistant([Pea.Content.text("The answer is ")], stop_reason: :error)
      iex> entries = [
      ...>   user,
      ...>   Pea.Session.Entry.assistant_message(session_id: "s1", message: partial),
      ...>   Pea.Session.Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
      ...> ]
      iex> Pea.Session.context(entries).entries |> Enum.map(& &1.type)
      [:user_message]
  """
  @spec context([Entry.t()], keyword()) :: Context.t()
  def context(entries, opts \\ []) when is_list(entries) do
    Context.new(
      session_id: session_id(entries, opts),
      system: Keyword.get(opts, :system),
      tools: Keyword.get(opts, :tools, []),
      entries: entries |> since_compaction() |> drop_unsendable()
    )
  end

  defp render(%Context{} = context, target) when target in [:continuation, :summarization] do
    context.entries
    |> Enum.flat_map(&render_entry(&1, target))
    |> Enum.reject(fn
      %Message.ToolResult{} -> false
      message -> message.content == []
    end)
  end

  @doc """
  Renders one `t:Pea.Session.Entry.t/0` into a list of `t:Pea.Message.t/0`
  structs for `target` (`:continuation` or `:summarization`).

    * `Pea.Session.Entry.UserMessage` - `[entry.message]`.
    * `Pea.Session.Entry.AssistantMessage` - `[entry.message]` under
      `:continuation`; under `:summarization`, drops `Pea.Content.Thinking`
      blocks and replaces each `Pea.Content.ToolCall` with a
      `"[called tool <name> with <json>]"` text block.
    * `Pea.Session.Entry.ToolResult` - `[Pea.Session.Entry.message(entry)]`
      under `:continuation`; under `:summarization`, a `Pea.Message.User`
      starting with `"[tool <name> returned]"` followed by `entry.content`.
      Each text block keeps its first #{@summary_result_chars} characters and
      ends with `"[... <n> more characters]"`. Each image becomes `"[image]"`.
    * `Pea.Session.Entry.Compaction` - a `Pea.Message.User` containing
      `entry.summary`.
    * `Pea.Session.Entry.Interruption` - a `Pea.Message.User` with
      `"[the user interrupted the turn]"`.
    * `Pea.Session.Entry.Notification` - a `Pea.Message.User` starting with
      `"[notification from <source>]"` followed by `entry.content`.
    * `Pea.Session.Entry.Error` - `[]`.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Session.render_entry(entry, :continuation) |> Enum.map(&Pea.Message.text/1)
      ["hi"]

  A compaction:

      iex> entry = Pea.Session.Entry.compaction(session_id: "s1", strategy: "s", summary: "they said hello")
      iex> Pea.Session.render_entry(entry, :continuation) |> Enum.map(&Pea.Message.text/1)
      ["they said hello"]
  """
  @spec render_entry(Entry.t(), Context.target()) :: [Message.t()]
  def render_entry(entry, target)

  def render_entry(%UserMessage{message: message}, _target), do: [message]

  def render_entry(%AssistantMessage{message: message}, :continuation), do: [message]

  def render_entry(%AssistantMessage{message: message}, :summarization) do
    [%{message | content: Enum.flat_map(message.content, &for_summary/1)}]
  end

  def render_entry(%ToolResult{} = entry, :continuation), do: [Entry.message(entry)]

  def render_entry(%ToolResult{} = entry, :summarization) do
    blocks = [
      Content.text("[tool #{entry.name} returned]")
      | Enum.map(entry.content, &shortened/1)
    ]

    [Message.user(blocks, timestamp: nil)]
  end

  def render_entry(%Compaction{} = entry, _target) do
    [Message.user(entry.summary, timestamp: nil)]
  end

  def render_entry(%Interruption{}, _target) do
    [Message.user("[the user interrupted the turn]", timestamp: nil)]
  end

  def render_entry(%Notification{} = entry, _target) do
    blocks = [Content.text("[notification from #{entry.source}]") | entry.content]

    [Message.user(blocks, timestamp: nil)]
  end

  def render_entry(%ErrorEntry{}, _target), do: []

  @doc """
  Renders a `Pea.Session.Context` into a `Pea.API.Context` for `target`.

  `target` defaults to `:continuation`. Each entry in `context.entries` is
  rendered with `render_entry/2`; any resulting `Pea.Message.User` or
  `Pea.Message.Assistant` with `content: []` is omitted.

  ## Examples

      iex> entries = [Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))]
      iex> context =
      ...>   entries
      ...>   |> Pea.Session.context(system: "Be brief.", tools: [])
      ...>   |> Pea.Session.to_api_context()
      iex> {context.system, Enum.map(context.messages, &Pea.Message.text/1)}
      {"Be brief.", ["hi"]}

  With tools:

      iex> tool = Pea.API.ToolDecl.new("read", "Read a file", %{"type" => "object"})
      iex> api_context =
      ...>   Pea.Session.context([], session_id: "s1", tools: [tool])
      ...>   |> Pea.Session.to_api_context()
      iex> Enum.map(api_context.tools, & &1.name)
      ["read"]
  """
  @spec to_api_context(Context.t(), Context.target()) :: API.Context.t()
  def to_api_context(%Context{} = context, target \\ :continuation) do
    API.Context.new(
      system: context.system,
      messages: render(context, target),
      tools: context.tools
    )
  end

  defp session_id(entries, opts) do
    Keyword.get_lazy(opts, :session_id, fn -> session_id_from_entries(entries) end)
  end

  defp session_id_from_entries(entries) do
    case Enum.uniq(Enum.map(entries, & &1.session_id)) do
      [id] -> id
      [] -> raise ArgumentError, "context/2 needs :session_id when entries is empty"
      ids -> raise ArgumentError, "entries span more than one session: #{inspect(ids)}"
    end
  end

  defp since_compaction(entries) do
    case Enum.find_index(Enum.reverse(entries), &match?(%Compaction{}, &1)) do
      nil -> entries
      from_end -> Enum.take(entries, -(from_end + 1))
    end
  end

  defp drop_unsendable(entries) do
    answerable =
      for %AssistantMessage{message: message} <- entries,
          not Message.failed?(message),
          call <- Message.tool_calls(message),
          into: MapSet.new(),
          do: call.id

    Enum.reject(entries, fn
      %AssistantMessage{message: message} -> Message.failed?(message)
      %ToolResult{tool_call_id: id} -> not MapSet.member?(answerable, id)
      %ErrorEntry{} -> true
      _entry -> false
    end)
  end

  defp shortened(%Content.Text{text: text} = block) do
    case String.length(text) - @summary_result_chars do
      more when more > 0 ->
        %{
          block
          | text: String.slice(text, 0, @summary_result_chars) <> "[... #{more} more characters]"
        }

      _fits ->
        block
    end
  end

  defp shortened(%Content.Image{}), do: Content.text("[image]")
  defp shortened(block), do: block

  defp for_summary(%Content.Thinking{}), do: []

  defp for_summary(%Content.ToolCall{} = call) do
    [Content.text("[called tool #{call.name} with #{JSON.encode!(call.arguments)}]")]
  end

  defp for_summary(block), do: [block]
end
