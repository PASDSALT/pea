defmodule Pea.API.SSE.Event do
  @moduledoc """
  One decoded Server-Sent Event frame emitted by `Pea.API.SSE.Decoder`.

  `:type` is the SSE `event:` field (or `nil` when absent), and `:data` is the
  joined `data:` lines, unparsed.
  """

  @enforce_keys [:type, :data]
  defstruct [:type, :data]

  @typedoc "A decoded SSE event."
  @type t :: %__MODULE__{type: String.t() | nil, data: binary()}
end
