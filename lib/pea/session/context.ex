defmodule Pea.Session.Context do
  @moduledoc """
  The active history of a session, from its latest compaction on.

  Holds the `:session_id`, `:system` prompt, surviving `:entries`, and
  `:tools` declarations (`t:Pea.API.ToolDecl.t/0`). Computed from a session log
  by `Pea.Session.context/2` and rendered into a `Pea.API.Context` by
  `Pea.Session.to_api_context/2`.

      context = Pea.Session.context(entries, session_id: "s1", system: "Be brief.")
      api_context = Pea.Session.to_api_context(context, :continuation)
  """

  alias Pea.API.ToolDecl
  alias Pea.Session.Entry

  @typedoc """
  Target mode for rendering a `Pea.Session.Context` into a `Pea.API.Context`
  with `Pea.Session.to_api_context/2`.

    * `:continuation` - renders the conversation for the next model turn.
    * `:summarization` - flattens tool calls, results, and compactions into
      plain text for a summarizer call.
  """
  @type target :: :continuation | :summarization

  @enforce_keys [:session_id]
  defstruct [:session_id, :system, entries: [], tools: []]

  @typedoc "A session's active context."
  @type t :: %__MODULE__{
          session_id: String.t(),
          system: String.t() | nil,
          entries: [Entry.t()],
          tools: [ToolDecl.t()]
        }

  @doc """
  Builds a `Pea.Session.Context` struct.

  ## Options

    * `:session_id` - required. Session identifier string.
    * `:system` - system prompt string. Defaults to `nil`.
    * `:entries` - list of `t:Pea.Session.Entry.t/0` structs. Defaults to `[]`.
    * `:tools` - list of `t:Pea.API.ToolDecl.t/0` structs. Defaults to `[]`.

  ## Examples

      iex> Pea.Session.Context.new(session_id: "s1").entries
      []
  """
  @spec new(keyword()) :: t()
  def new(opts), do: struct!(__MODULE__, opts)
end
