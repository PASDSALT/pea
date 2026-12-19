defmodule Pea.Content do
  @moduledoc """
  Content blocks carried inside a `Pea.Message` or a `Pea.Session.Entry`.

  A message's `:content` field is a list of blocks:

    * `Pea.Content.Text` - plain text, built with `text/1`.
    * `Pea.Content.Thinking` - model reasoning, built with `thinking/2`.
    * `Pea.Content.ToolCall` - a model request to run a tool, built with `tool_call/3`.
    * `Pea.Content.Image` - an image as raw bytes and a MIME type, built with `image/2`.
  """

  alias Pea.Content.{Image, Text, Thinking, ToolCall}

  @typedoc "Any content block."
  @type t :: Text.t() | Thinking.t() | ToolCall.t() | Image.t()

  @typedoc "The `:type` tag of a content block."
  @type tag :: :text | :thinking | :tool_call | :image

  defmodule Text do
    @moduledoc "A plain text content block."

    @enforce_keys [:text]
    defstruct [:text, type: :text]

    @typedoc "A text block."
    @type t :: %__MODULE__{text: String.t(), type: :text}
  end

  defmodule Thinking do
    @moduledoc """
    A model reasoning block.

    Providers that verify or redact reasoning blocks attach an opaque
    `:signature` string so the block can be sent back in subsequent turns. When
    the provider withholds the reasoning text itself, `:redacted?` is `true`
    and `:thinking` is `""`.
    """

    @enforce_keys [:thinking]
    defstruct [:thinking, :signature, redacted?: false, type: :thinking]

    @typedoc "A thinking block."
    @type t :: %__MODULE__{
            thinking: String.t(),
            signature: String.t() | nil,
            redacted?: boolean(),
            type: :thinking
          }
  end

  defmodule ToolCall do
    @moduledoc """
    A request from the model to run a tool.

    `:id` is the provider's call identifier, matched by
    `t:Pea.Message.ToolResult.t/0`. `:name` is the tool name and `:arguments`
    is a string-keyed map of decoded JSON arguments.
    """

    @enforce_keys [:id, :name]
    defstruct [:id, :name, arguments: %{}, type: :tool_call]

    @typedoc "A tool call block."
    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            arguments: %{optional(String.t()) => term()},
            type: :tool_call
          }
  end

  defmodule Image do
    @moduledoc """
    An image content block holding raw bytes and a MIME type.

    See [How to send and read images](how-to-send-and-read-images.md).
    """

    @enforce_keys [:data, :mime_type]
    defstruct [:data, :mime_type, type: :image]

    @typedoc "An image block."
    @type t :: %__MODULE__{data: binary(), mime_type: String.t(), type: :image}
  end

  @doc """
  Builds a `Pea.Content.Text` block.

  ## Examples

      iex> Pea.Content.text("hello")
      %Pea.Content.Text{text: "hello"}
  """
  @spec text(String.t()) :: Text.t()
  def text(text) when is_binary(text), do: %Text{text: text}

  @doc """
  Builds a `Pea.Content.Thinking` block.

  ## Options

    * `:signature` - opaque token from the provider for verifying or replaying
      the block. Defaults to `nil`.
    * `:redacted?` - whether the reasoning text was withheld by the provider.
      Defaults to `false`.

  ## Examples

      iex> Pea.Content.thinking("Let me consider")
      %Pea.Content.Thinking{thinking: "Let me consider", signature: nil, redacted?: false}
  """
  @spec thinking(String.t(), keyword()) :: Thinking.t()
  def thinking(thinking, opts \\ []) when is_binary(thinking) do
    %Thinking{
      thinking: thinking,
      signature: Keyword.get(opts, :signature),
      redacted?: Keyword.get(opts, :redacted?, false)
    }
  end

  @doc """
  Builds a `Pea.Content.ToolCall` block.

  `arguments` defaults to `%{}`.

  ## Examples

      iex> Pea.Content.tool_call("call_1", "read", %{"path" => "mix.exs"})
      %Pea.Content.ToolCall{id: "call_1", name: "read", arguments: %{"path" => "mix.exs"}}
  """
  @spec tool_call(String.t(), String.t(), map()) :: ToolCall.t()
  def tool_call(id, name, arguments \\ %{})
      when is_binary(id) and is_binary(name) and is_map(arguments) do
    %ToolCall{id: id, name: name, arguments: arguments}
  end

  @doc """
  Builds a `Pea.Content.Image` block from raw image bytes and a MIME type.

  ## Examples

      iex> Pea.Content.image(<<137, 80, 78, 71>>, "image/png")
      %Pea.Content.Image{data: <<137, 80, 78, 71>>, mime_type: "image/png"}
  """
  @spec image(binary(), String.t()) :: Image.t()
  def image(data, mime_type) when is_binary(data) and is_binary(mime_type) do
    %Image{data: data, mime_type: mime_type}
  end
end
