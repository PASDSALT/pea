defmodule Pea.API.Decoder do
  @moduledoc """
  Behaviour for framing streamed response bytes into protocol events.

      socket bytes ──Decoder──▶ protocol events ──Translator──▶ [Pea.API.Event]

  A decoder buffers arbitrary socket chunks and emits complete frames for a
  `Pea.API.Translator` to translate into `t:Pea.API.Event.t/0` tuples.
  `Pea.API.SSE.Decoder` implements this behaviour for Server-Sent Events
  (`text/event-stream`).

      decoder = Pea.API.SSE.Decoder.new()
      {:ok, events, decoder} = Pea.API.SSE.Decoder.decode(decoder, bytes)
      {trailing, _decoder} = Pea.API.SSE.Decoder.flush(decoder)
  """

  alias Pea.Error

  @typedoc "Decoder state holding buffered partial frames."
  @type state :: term()

  @typedoc "A decoded protocol frame passed to `Pea.API.Translator`."
  @type event :: term()

  @doc "Decodes socket bytes into whole protocol events and buffers the remainder."
  @callback decode(state(), binary()) ::
              {:ok, [event()], state()}
              | {:error, Error.t(), [event()], state()}

  @doc "Decodes whatever the end of the body left in the buffer."
  @callback flush(state()) :: {[event()], state()}

  @doc """
  Builds a `:protocol` `t:Pea.Error.t/0` for a framing error.

  ## Examples

      iex> error = Pea.API.Decoder.protocol_error({:message_checksum, %{expected: 0}})
      iex> {error.type, error.detail.reason, error.detail.expected}
      {:protocol, :message_checksum, 0}
  """
  @spec protocol_error({atom(), map()}) :: Error.t()
  def protocol_error({reason, detail}) do
    Error.new(:protocol,
      message: "the response framing did not decode: #{reason}",
      detail: Map.put(detail, :reason, reason)
    )
  end
end
