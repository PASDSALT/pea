defmodule Pea.Session.Entry do
  @moduledoc """
  Entries recorded in a `Pea.Session.Log`.

  A session log consists of seven entry structs:

    * `Pea.Session.Entry.UserMessage` - a user turn, built with `user_message/1`.
    * `Pea.Session.Entry.AssistantMessage` - a model response, built with `assistant_message/1`.
    * `Pea.Session.Entry.ToolResult` - a tool call's output, built with `tool_result/1`.
    * `Pea.Session.Entry.Compaction` - a compaction cover and summary, built with `compaction/1`.
    * `Pea.Session.Entry.Error` - a turn failure, built with `error/1`.
    * `Pea.Session.Entry.Interruption` - an aborted turn marker, built with `interruption/1`.
    * `Pea.Session.Entry.Notification` - a message from a non-user source, built with `notification/1`.

  Every constructor takes a keyword list with two shared options:

    * `:session_id` - required. Session identifier string.
    * `:seq` - the entry's 0-based position in the session, a `t:seq/0`.
      Defaults to `0`.

  `{session_id, seq}` uniquely identifies an entry.

      first = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))

      reply =
        Pea.Session.Entry.assistant_message(
          session_id: "s1",
          seq: first.seq + 1,
          message: Pea.Message.assistant([Pea.Content.text("hello")], stop_reason: :stop)
        )
  """

  alias Pea.Message

  alias Pea.Session.Entry.{
    AssistantMessage,
    Compaction,
    Interruption,
    Notification,
    ToolResult,
    UserMessage
  }

  alias Pea.Session.Entry.Error, as: ErrorEntry

  @typedoc "Any session log entry."
  @type t ::
          UserMessage.t()
          | AssistantMessage.t()
          | ToolResult.t()
          | Compaction.t()
          | ErrorEntry.t()
          | Interruption.t()
          | Notification.t()

  @typedoc "The `:type` tag of an entry."
  @type type ::
          :user_message
          | :assistant_message
          | :tool_result
          | :compaction
          | :error
          | :interruption
          | :notification

  @typedoc "An entry's 0-based position in its session."
  @type seq :: non_neg_integer()

  defmodule UserMessage do
    @moduledoc "An entry recording a `Pea.Message.User`."

    @enforce_keys [:session_id, :message]
    defstruct [:session_id, :message, seq: 0, type: :user_message]

    @typedoc "A user-message entry."
    @type t :: %__MODULE__{
            type: :user_message,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            message: Pea.Message.User.t()
          }
  end

  defmodule AssistantMessage do
    @moduledoc "An entry recording a `Pea.Message.Assistant`."

    @enforce_keys [:session_id, :message]
    defstruct [:session_id, :message, seq: 0, type: :assistant_message]

    @typedoc "An assistant-message entry."
    @type t :: %__MODULE__{
            type: :assistant_message,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            message: Pea.Message.Assistant.t()
          }
  end

  defmodule ToolResult do
    @moduledoc "An entry recording the output of a tool call."

    @enforce_keys [:session_id, :tool_call_id, :name, :content]
    defstruct [
      :session_id,
      :tool_call_id,
      :name,
      :content,
      error?: false,
      seq: 0,
      type: :tool_result
    ]

    @typedoc "A tool-result entry."
    @type t :: %__MODULE__{
            type: :tool_result,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            tool_call_id: String.t(),
            name: String.t(),
            content: [Pea.Content.t()],
            error?: boolean()
          }
  end

  defmodule Compaction do
    @moduledoc """
    An entry recording a compaction run.

    The compaction replaces every entry before it. `:summary` holds the
    replacement text, `:strategy` names the compactor strategy, and `:usage`
    records any token usage spent producing `:summary`.
    """

    @enforce_keys [:session_id, :strategy, :summary]
    defstruct [
      :session_id,
      :summary,
      :strategy,
      :usage,
      seq: 0,
      type: :compaction
    ]

    @typedoc "A compaction entry."
    @type t :: %__MODULE__{
            type: :compaction,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            summary: String.t(),
            strategy: String.t(),
            usage: Pea.Usage.t() | nil
          }
  end

  defmodule Error do
    @moduledoc """
    An entry recording a failure in the session log.

    `:error` holds the `t:Pea.Error.t/0` and `:phase` records where the turn
    failed (`"call_model"` or `"compact"`).
    """

    @enforce_keys [:session_id, :error]
    defstruct [:session_id, :error, :phase, seq: 0, type: :error]

    @typedoc "An error entry."
    @type t :: %__MODULE__{
            type: :error,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            error: Pea.Error.t(),
            phase: String.t() | nil
          }
  end

  defmodule Interruption do
    @moduledoc "An entry recording an interrupted turn."

    @enforce_keys [:session_id]
    defstruct [:session_id, seq: 0, type: :interruption]

    @typedoc "An interruption entry."
    @type t :: %__MODULE__{
            type: :interruption,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t()
          }
  end

  defmodule Notification do
    @moduledoc """
    An entry recording a message from a non-user source, such as a background
    task or host process.
    """

    @enforce_keys [:session_id, :source, :content]
    defstruct [
      :session_id,
      :source,
      :timestamp,
      content: [],
      seq: 0,
      type: :notification
    ]

    @typedoc "A notification entry."
    @type t :: %__MODULE__{
            type: :notification,
            seq: Pea.Session.Entry.seq(),
            session_id: String.t(),
            source: String.t(),
            content: [Pea.Content.t()],
            timestamp: DateTime.t() | nil
          }
  end

  @doc """
  Builds a `Pea.Session.Entry.UserMessage` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:message` - required. A `t:Pea.Message.User.t/0`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(
      ...>   session_id: "s1",
      ...>   message: Pea.Message.user("hi")
      ...> )
      iex> {entry.type, entry.seq, Pea.Message.text(entry.message)}
      {:user_message, 0, "hi"}
  """
  @spec user_message(keyword()) :: UserMessage.t()
  def user_message(opts), do: build(UserMessage, opts)

  @doc """
  Builds a `Pea.Session.Entry.AssistantMessage` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:message` - required. A `t:Pea.Message.Assistant.t/0`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.assistant_message(
      ...>   session_id: "s1",
      ...>   seq: 1,
      ...>   message: Pea.Message.assistant([Pea.Content.text("hello")], stop_reason: :stop)
      ...> )
      iex> {entry.type, entry.seq, entry.message.stop_reason}
      {:assistant_message, 1, :stop}
  """
  @spec assistant_message(keyword()) :: AssistantMessage.t()
  def assistant_message(opts), do: build(AssistantMessage, opts)

  @doc """
  Builds a `Pea.Session.Entry.ToolResult` struct.

  Invalid UTF-8 byte sequences and NUL (`<<0>>`) bytes inside `Pea.Content.Text`
  blocks are replaced with `U+FFFD` so the entry can be encoded to JSON and
  stored cleanly.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:tool_call_id` - required. Identifier of the `Pea.Content.ToolCall` this
      result answers.
    * `:name` - required. The tool's name string.
    * `:content` - tool output as a `t:String.t/0` (wrapped in a single
      `Pea.Content.Text` block) or a list of `t:Pea.Content.t/0` blocks.
      Defaults to `""`.
    * `:error?` - whether the tool execution failed. Defaults to `false`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.tool_result(
      ...>   session_id: "s1",
      ...>   tool_call_id: "call_1",
      ...>   name: "read",
      ...>   content: "short output"
      ...> )
      iex> {entry.content, entry.error?}
      {[%Pea.Content.Text{text: "short output"}], false}

      iex> Pea.Session.Entry.tool_result(
      ...>   session_id: "s1",
      ...>   tool_call_id: "call_1",
      ...>   name: "bash",
      ...>   content: <<"a", 0x80, 0, "b">>
      ...> ).content
      [%Pea.Content.Text{text: "a\uFFFD\uFFFDb"}]
  """
  @spec tool_result(keyword()) :: ToolResult.t()
  def tool_result(opts) do
    {content, opts} = Keyword.pop(opts, :content, "")

    build(ToolResult, Keyword.put(opts, :content, storable(content)))
  end

  @doc """
  Builds a `Pea.Session.Entry.Compaction` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:strategy` - required. Strategy name string. Any non-string value raises
      `ArgumentError`.
    * `:summary` - required. Text that replaces every earlier entry.
    * `:usage` - token usage spent producing `:summary`, a `t:Pea.Usage.t/0` or
      `nil`. Defaults to `nil`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.compaction(
      ...>   session_id: "s1",
      ...>   summary: "they discussed the plan",
      ...>   strategy: "summary"
      ...> )
      iex> {entry.type, entry.strategy, entry.summary}
      {:compaction, "summary", "they discussed the plan"}

      iex> Pea.Session.Entry.compaction(session_id: "s1", summary: "s", strategy: Pea.Compactor.Summary)
      ** (ArgumentError) :strategy is a string, because a strategy's name is not a value Pea owns and a stored one must not be converted to an atom. Got: Pea.Compactor.Summary
  """
  @spec compaction(keyword()) :: Compaction.t()
  def compaction(opts) do
    strategy!(opts)

    build(Compaction, opts)
  end

  # Checked here rather than left to `@enforce_keys`: the field is an open set, so
  # nothing downstream can whitelist a stored name, and an atom that reached the log
  # would decode back as the string `"Elixir.…"`. A missing `:strategy` is `@enforce_keys`' business, not this one's.
  defp strategy!(opts) do
    case Keyword.fetch(opts, :strategy) do
      {:ok, strategy} when is_binary(strategy) ->
        :ok

      :error ->
        :ok

      {:ok, other} ->
        raise ArgumentError,
              ":strategy is a string, because a strategy's name is not a value Pea " <>
                "owns and a stored one must not be converted to an atom. " <>
                "Got: #{inspect(other)}"
    end
  end

  @doc """
  Builds a `Pea.Session.Entry.Error` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:error` - required. A `t:Pea.Error.t/0`.
    * `:phase` - where the turn was when it failed (`"call_model"` or
      `"compact"` in a log Pea writes). Defaults to `nil`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.error(
      ...>   session_id: "s1",
      ...>   error: Pea.Error.new(:transport, message: "socket closed"),
      ...>   phase: "call_model"
      ...> )
      iex> {entry.type, entry.error.type, entry.phase}
      {:error, :transport, "call_model"}
  """
  @spec error(keyword()) :: ErrorEntry.t()
  def error(opts), do: build(ErrorEntry, opts)

  @doc """
  Builds a `Pea.Session.Entry.Interruption` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.interruption(session_id: "s1", seq: 1)
      iex> {entry.type, entry.seq}
      {:interruption, 1}
  """
  @spec interruption(keyword()) :: Interruption.t()
  def interruption(opts), do: build(Interruption, opts)

  @doc """
  Builds a `Pea.Session.Entry.Notification` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:source` - required. Sender identifier string.
    * `:content` - required. List of `t:Pea.Content.t/0` blocks.
    * `:timestamp` - when the notification was created, a `t:DateTime.t/0` or
      `nil`. Defaults to `DateTime.utc_now/0`.
    * `:seq` - entry position, a `t:seq/0`. Defaults to `0`.

  ## Examples

      iex> entry = Pea.Session.Entry.notification(
      ...>   session_id: "s1",
      ...>   source: "ci",
      ...>   content: [Pea.Content.text("build finished")],
      ...>   timestamp: nil
      ...> )
      iex> {entry.type, entry.source, entry.content}
      {:notification, "ci", [%Pea.Content.Text{text: "build finished"}]}
  """
  @spec notification(keyword()) :: Notification.t()
  def notification(opts) do
    build(Notification, Keyword.put_new_lazy(opts, :timestamp, &DateTime.utc_now/0))
  end

  @doc """
  Returns the `t:Pea.Message.t/0` an entry contributes directly to a model's
  context, or `nil`.

  `Pea.Session.Entry.Compaction`, `Pea.Session.Entry.Error`,
  `Pea.Session.Entry.Interruption`, and `Pea.Session.Entry.Notification` return
  `nil`. A `Pea.Session.Entry.ToolResult` builds a `Pea.Message.ToolResult` from
  its `:content` with `timestamp: nil`.

  ## Examples

      iex> Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      ...> |> Pea.Session.Entry.message()
      ...> |> Pea.Message.text()
      "hi"

      iex> entry = Pea.Session.Entry.tool_result(
      ...>   session_id: "s1", tool_call_id: "c1", name: "read", content: "out"
      ...> )
      iex> Pea.Session.Entry.message(entry) == Pea.Session.Entry.message(entry)
      true
  """
  @spec message(t()) :: Message.t() | nil
  def message(%UserMessage{message: message}), do: message
  def message(%AssistantMessage{message: message}), do: message

  def message(%ToolResult{} = entry) do
    Message.tool_result(entry.tool_call_id, entry.name, entry.content,
      error?: entry.error?,
      timestamp: nil
    )
  end

  def message(%Compaction{}), do: nil
  def message(%ErrorEntry{}), do: nil
  def message(%Interruption{}), do: nil
  def message(%Notification{}), do: nil

  defp storable(content) when is_binary(content), do: storable([Pea.Content.text(content)])

  defp storable(content) when is_list(content) do
    Enum.map(content, fn
      %Pea.Content.Text{text: text} = block -> %{block | text: storable_text(text)}
      block -> block
    end)
  end

  defp storable_text(content) when is_binary(content) do
    {text, held, _replaced} = Pea.Shell.decode(content)
    text = if held == "", do: text, else: text <> Pea.Shell.replacement()

    String.replace(text, <<0>>, Pea.Shell.replacement())
  end

  defp build(kind, opts) do
    seq!(opts)
    struct!(kind, Keyword.delete(opts, :type))
  end

  defp seq!(opts) do
    case Keyword.fetch(opts, :seq) do
      :error ->
        :ok

      {:ok, seq} when is_integer(seq) and seq >= 0 ->
        :ok

      {:ok, other} ->
        raise ArgumentError, ":seq must be a non-negative integer, got: #{inspect(other)}"
    end
  end
end
