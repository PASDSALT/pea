defmodule Pea.API.Context do
  @moduledoc """
  The request inputs for a `Pea.API` model call.

  Holds the `:system` prompt, conversation `:messages`, and available `:tools`
  declarations (`t:Pea.API.ToolDecl.t/0`). Built directly with `new/1` or
  rendered from a `Pea.Session.Context` with `Pea.Session.to_api_context/2`.

      context =
        Pea.API.Context.new(
          system: "Answer in one sentence.",
          messages: [Pea.Message.user("What is a fold?")]
        )
  """

  alias Pea.Message
  alias Pea.API.ToolDecl

  defstruct system: nil, messages: [], tools: []

  @typedoc "One call's request inputs."
  @type t :: %__MODULE__{
          system: String.t() | nil,
          messages: [Message.t()],
          tools: [ToolDecl.t()]
        }

  @doc """
  Builds a `Pea.API.Context` struct.

  ## Options

    * `:system` - system prompt string. Defaults to `nil`.
    * `:messages` - list of `t:Pea.Message.t/0` structs. Defaults to `[]`.
    * `:tools` - list of `t:Pea.API.ToolDecl.t/0` structs. Defaults to `[]`.

  ## Examples

      iex> Pea.API.Context.new(messages: [Pea.Message.user("hi")]).system
      nil
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []), do: struct!(%__MODULE__{}, opts)

  @doc """
  Appends a `t:Pea.Message.t/0` or a list of messages to `context.messages`.

  ## Examples

      iex> Pea.API.Context.new()
      ...> |> Pea.API.Context.append(Pea.Message.user("one"))
      ...> |> Pea.API.Context.append([Pea.Message.user("two"), Pea.Message.user("three")])
      ...> |> then(&length(&1.messages))
      3
  """
  @spec append(t(), Message.t() | [Message.t()]) :: t()
  def append(%__MODULE__{} = context, messages) when is_list(messages) do
    %{context | messages: context.messages ++ messages}
  end

  def append(%__MODULE__{} = context, message), do: append(context, [message])
end
