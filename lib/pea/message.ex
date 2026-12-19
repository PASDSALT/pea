defmodule Pea.Message do
  @moduledoc """
  Conversation messages carried in a `Pea.Session.Entry` or `Pea.API.Context`.

  A conversation consists of three message structs:

    * `Pea.Message.User` - a user turn, built with `user/2`.
    * `Pea.Message.Assistant` - a model response, built with `assistant/2`.
    * `Pea.Message.ToolResult` - the output of a tool call, built with `tool_result/4`.
  """

  alias Pea.Content
  alias Pea.Message.{Assistant, ToolResult, User}

  @typedoc "Any message."
  @type t :: User.t() | Assistant.t() | ToolResult.t()

  @typedoc "The `:role` tag of a message."
  @type role :: :user | :assistant | :tool_result

  @typedoc """
  Why the model stopped generating.

    * `:pending` - generation has not completed yet.
    * `:stop` - the model finished its turn naturally.
    * `:max_tokens` - the output token limit was reached.
    * `:context_overflow` - the input and output exceeded the model's context window.
    * `:tool_use` - the model stopped to request one or more tool calls.
    * `:refusal` - the model refused the request on safety or policy grounds.
    * `:error` - generation failed with an error (details in `:error`).
    * `:aborted` - the caller cancelled the stream.

  The provider's unmapped stop reason string is stored in `:raw_stop_reason` on
  `Pea.Message.Assistant`.
  """
  @type stop_reason ::
          :pending
          | :stop
          | :max_tokens
          | :context_overflow
          | :tool_use
          | :refusal
          | :error
          | :aborted

  defmodule User do
    @moduledoc "A user message."

    @enforce_keys [:content]
    defstruct [:content, :timestamp, role: :user]

    @typedoc "A user message."
    @type t :: %__MODULE__{
            content: [Pea.Content.t()],
            timestamp: DateTime.t() | nil,
            role: :user
          }
  end

  defmodule Assistant do
    @moduledoc """
    A model response message.

    In addition to `:content` blocks, an assistant message records the model and
    provider identifiers, token `:usage`, the normalised `:stop_reason` and
    provider `:raw_stop_reason`, any `:error` that terminated the stream, and
    the provider's `:request_id`.
    """

    @enforce_keys [:content]
    defstruct [
      :model,
      :provider,
      :usage,
      :raw_stop_reason,
      :error,
      :request_id,
      :timestamp,
      content: [],
      stop_reason: :pending,
      role: :assistant
    ]

    @typedoc "An assistant message."
    @type t :: %__MODULE__{
            role: :assistant,
            content: [Pea.Content.t()],
            model: String.t() | nil,
            provider: String.t() | nil,
            usage: Pea.Usage.t() | nil,
            stop_reason: Pea.Message.stop_reason(),
            raw_stop_reason: String.t() | nil,
            error: Pea.Error.t() | nil,
            request_id: String.t() | nil,
            timestamp: DateTime.t() | nil
          }
  end

  defmodule ToolResult do
    @moduledoc """
    The output of a tool call.

    Paired with a `Pea.Content.ToolCall` block by `:tool_call_id`. When `:error?`
    is `true`, the tool failed and `:content` describes the error.
    """

    @enforce_keys [:tool_call_id, :tool_name, :content]
    defstruct [:tool_call_id, :tool_name, :content, :timestamp, error?: false, role: :tool_result]

    @typedoc "A tool result message."
    @type t :: %__MODULE__{
            role: :tool_result,
            tool_call_id: String.t(),
            tool_name: String.t(),
            content: [Pea.Content.t()],
            error?: boolean(),
            timestamp: DateTime.t() | nil
          }
  end

  @doc """
  Builds a `Pea.Message.User` struct.

  `content` may be a `t:String.t/0` (wrapped in a single `Pea.Content.Text`
  block) or a list of `t:Pea.Content.t/0` blocks.

  ## Options

    * `:timestamp` - when the message was created, a `t:DateTime.t/0`. Defaults
      to `DateTime.utc_now/0`.

  ## Examples

      iex> Pea.Message.user("hi").content
      [%Pea.Content.Text{text: "hi"}]
  """
  @spec user(String.t() | [Content.t()], keyword()) :: User.t()
  def user(content, opts \\ [])

  def user(text, opts) when is_binary(text), do: user([Content.text(text)], opts)

  def user(content, opts) when is_list(content) do
    opts = Keyword.validate!(opts, [:timestamp])
    %User{content: content, timestamp: timestamp(opts)}
  end

  @assistant_opts [
    :model,
    :provider,
    :usage,
    :stop_reason,
    :raw_stop_reason,
    :error,
    :request_id,
    :timestamp
  ]

  @doc """
  Builds a `Pea.Message.Assistant` struct from a list of `t:Pea.Content.t/0` blocks.

  ## Options

    * `:model` - model identifier string. Defaults to `nil`.
    * `:provider` - provider name string. Defaults to `nil`.
    * `:usage` - token usage for the turn, a `t:Pea.Usage.t/0`. Defaults to `nil`.
    * `:stop_reason` - normalised `t:stop_reason/0`. Defaults to `:pending`.
    * `:raw_stop_reason` - unmapped stop reason string from the provider.
      Defaults to `nil`.
    * `:error` - error that ended generation, a `t:Pea.Error.t/0`. Defaults to `nil`.
    * `:request_id` - provider request identifier string. Defaults to `nil`.
    * `:timestamp` - when the message was created, a `t:DateTime.t/0`. Defaults
      to `DateTime.utc_now/0`.

  ## Examples

      iex> Pea.Message.assistant([Pea.Content.text("hello")], stop_reason: :stop).stop_reason
      :stop

      iex> Pea.Message.assistant([Pea.Content.text("hello")]).content
      [%Pea.Content.Text{text: "hello"}]
  """
  @spec assistant([Content.t()], keyword()) :: Assistant.t()
  def assistant(content, opts \\ []) when is_list(content) do
    opts = Keyword.validate!(opts, @assistant_opts)

    struct!(
      %Assistant{content: content, timestamp: timestamp(opts)},
      Keyword.delete(opts, :timestamp)
    )
  end

  @doc """
  Builds a `Pea.Message.ToolResult` struct.

  `content` may be a `t:String.t/0` (wrapped in a single `Pea.Content.Text`
  block) or a list of `t:Pea.Content.t/0` blocks.

  ## Options

    * `:error?` - whether the tool execution failed. Defaults to `false`.
    * `:timestamp` - when the result was created, a `t:DateTime.t/0`. Defaults
      to `DateTime.utc_now/0`.

  ## Examples

      iex> result = Pea.Message.tool_result("call_1", "read", "file contents")
      iex> {result.tool_call_id, result.error?}
      {"call_1", false}
  """
  @spec tool_result(String.t(), String.t(), String.t() | [Content.t()], keyword()) ::
          ToolResult.t()
  def tool_result(tool_call_id, tool_name, content, opts \\ [])

  def tool_result(tool_call_id, tool_name, text, opts) when is_binary(text) do
    tool_result(tool_call_id, tool_name, [Content.text(text)], opts)
  end

  def tool_result(tool_call_id, tool_name, content, opts) when is_list(content) do
    opts = Keyword.validate!(opts, [:error?, :timestamp])

    %ToolResult{
      tool_call_id: tool_call_id,
      tool_name: tool_name,
      content: content,
      error?: Keyword.get(opts, :error?, false),
      timestamp: timestamp(opts)
    }
  end

  @doc """
  Concatenates the `Pea.Content.Text` blocks of a message into a single string.

  Non-text blocks (such as `Pea.Content.Thinking` and `Pea.Content.ToolCall`) are
  ignored.

  ## Examples

      iex> Pea.Message.text(Pea.Message.user("hello"))
      "hello"

      iex> Pea.Message.assistant([
      ...>   Pea.Content.thinking("hmm"),
      ...>   Pea.Content.text("he"),
      ...>   Pea.Content.text("llo")
      ...> ], []) |> Pea.Message.text()
      "hello"
  """
  @spec text(t()) :: String.t()
  def text(%kind{content: content}) when kind in [User, Assistant, ToolResult] do
    content
    |> Enum.filter(&is_struct(&1, Content.Text))
    |> Enum.map_join(& &1.text)
  end

  @doc """
  Returns the `Pea.Content.ToolCall` blocks in a message, in order.

  ## Examples

      iex> Pea.Message.assistant([Pea.Content.tool_call("c1", "read")], [])
      ...> |> Pea.Message.tool_calls()
      ...> |> Enum.map(& &1.name)
      ["read"]
  """
  @spec tool_calls(t()) :: [Content.ToolCall.t()]
  def tool_calls(%kind{content: content}) when kind in [User, Assistant, ToolResult] do
    Enum.filter(content, &is_struct(&1, Content.ToolCall))
  end

  @doc """
  Returns `true` when an assistant message represents a failed generation.

  An assistant message is considered failed when `:stop_reason` is:

    * `:error`
    * `:context_overflow`
    * `:tool_use` with no `Pea.Content.ToolCall` blocks in `:content`

  ## Examples

      iex> Pea.Message.assistant([Pea.Content.text("half an ans")], stop_reason: :error)
      ...> |> Pea.Message.failed?()
      true

      iex> Pea.Message.assistant([], stop_reason: :tool_use) |> Pea.Message.failed?()
      true

      iex> Pea.Message.assistant([Pea.Content.tool_call("c1", "read")], stop_reason: :tool_use)
      ...> |> Pea.Message.failed?()
      false

      iex> Pea.Message.assistant([],
      ...>   stop_reason: :context_overflow, raw_stop_reason: "MODEL_CONTEXT_WINDOW_EXCEEDED"
      ...> ) |> Pea.Message.failed?()
      true
  """
  @spec failed?(Assistant.t()) :: boolean()
  def failed?(%Assistant{stop_reason: :error}), do: true

  def failed?(%Assistant{stop_reason: :tool_use, content: content}) do
    not Enum.any?(content, &is_struct(&1, Content.ToolCall))
  end

  def failed?(%Assistant{stop_reason: :context_overflow}), do: true
  def failed?(%Assistant{}), do: false

  defp timestamp(opts), do: Keyword.get_lazy(opts, :timestamp, &DateTime.utc_now/0)
end
