defmodule Pea.API.Translator do
  @moduledoc """
  Behaviour for translating decoded protocol events into `t:Pea.API.Event.t/0`
  tuples and assembling the final `t:Pea.Message.Assistant.t/0`.

      socket bytes ──Decoder──▶ protocol events ──Translator──▶ [Pea.API.Event]

  A provider returns `{module, state}` from `c:Pea.API.Provider.translator/1`.
  As the stream arrives, the request process calls:

    1. `c:put_request_id/2` once response headers arrive.
    2. `c:translate/2` for each batch of events from `Pea.API.Decoder`.
    3. `c:finish/2` when the stream ends or fails, producing the single
       terminal `t:Pea.API.Event.t/0`.

  Providers that `use Pea.API.Messages` get a `/v1/messages` translator
  automatically.
  """

  alias Pea.API.{Decoder, Event}
  alias Pea.{Error, Message}

  @typedoc "Translator state accumulating content blocks and metadata across the stream."
  @type state :: term()

  @doc """
  Turns protocol events into `t:Pea.API.Event.t/0`s and updates the state.
  """
  @callback translate(state(), [Decoder.event()]) ::
              {:ok, [Event.t()], state()} | {:error, Error.t(), state()}

  @doc """
  Records the request id `c:Pea.API.Provider.request_id/2` read off the response headers.
  `nil` when the header is absent.
  """
  @callback put_request_id(state(), String.t() | nil) :: state()

  @doc """
  Returns the message assembled so far. Partial mid-stream, complete at the end.
  """
  @callback message(state()) :: Message.Assistant.t()

  @doc """
  Builds the terminal `t:Pea.API.Event.t/0` (`{:message_end, ...}` or `{:error, ...}`).

  Receives `nil` when the stream closed normally, or the `t:Pea.Error.t/0` that
  stopped it.
  """
  @callback finish(state(), Error.t() | nil) :: Event.t()
end
