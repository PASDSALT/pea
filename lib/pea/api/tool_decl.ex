defmodule Pea.API.ToolDecl do
  @moduledoc """
  A tool declaration carried in `Pea.API.Context` and returned by
  `c:Pea.Tool.spec/1`.

    * `:name` - tool name string.
    * `:description` - instructions and behaviour shown to the model.
    * `:input_schema` - JSON Schema map for the tool's input arguments.
    * `:output_schema` - optional JSON Schema map for the structured value
      returned to `Pea.Tool.Codemode` scripts (used by `Pea.Codemode.TypeScript`).

      tool =
        Pea.API.ToolDecl.new("read", "Read a file", %{
          "type" => "object",
          "properties" => %{"path" => %{"type" => "string"}},
          "required" => ["path"]
        })

      context = Pea.API.Context.new(tools: [tool])
  """

  @enforce_keys [:name, :description, :input_schema]
  defstruct [:name, :description, :input_schema, :output_schema]

  @typedoc "A tool declaration."
  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          output_schema: map() | nil
        }

  @doc """
  Builds a `Pea.API.ToolDecl` struct.

  ## Options

    * `:output_schema` - JSON Schema map describing the structured value a
      codemode script receives from `Pea.Tool.call/3`. Defaults to `nil`.

  ## Examples

      iex> Pea.API.ToolDecl.new("read", "Read a file", %{
      ...>   "type" => "object",
      ...>   "properties" => %{"path" => %{"type" => "string"}},
      ...>   "required" => ["path"]
      ...> }).name
      "read"

      iex> Pea.API.ToolDecl.new("count", "Count lines", %{"type" => "object"},
      ...>   output_schema: %{"type" => "object", "properties" => %{"lines" => %{"type" => "integer"}}}
      ...> ).output_schema["properties"]["lines"]
      %{"type" => "integer"}
  """
  @spec new(String.t(), String.t(), map(), keyword()) :: t()
  def new(name, description, input_schema, opts \\ [])
      when is_binary(name) and is_binary(description) and is_map(input_schema) do
    opts = Keyword.validate!(opts, [:output_schema])

    %__MODULE__{
      name: name,
      description: description,
      input_schema: input_schema,
      output_schema: Keyword.get(opts, :output_schema)
    }
  end
end
