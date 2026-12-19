defmodule Pea.API.SSE.Decoder do
  @max_buffer 8_388_608

  @moduledoc """
  Decodes Server-Sent Events incrementally. Implements `Pea.API.Decoder`.

      {:ok, [], decoder} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), "event: ping\\ndata: {")
      {:ok, [event], _decoder} = Pea.API.SSE.Decoder.decode(decoder, "}\\n\\n")
      event.data
      # => "{}"

  Providers on the Messages wire return
  `{Pea.API.SSE.Decoder, Pea.API.SSE.Decoder.new()}` from
  `c:Pea.API.Provider.decoder/1`.

  ## Format

  An event is a run of `field: value` lines ended by a blank line. Multiple
  `data:` lines are joined with `"\n"`. Comment lines (starting with `:`) and
  blocks without `data:` lines are ignored.

      event: content_block_delta
      data: {"type":"content_block_delta","index":0,"delta":{...}}

  See the [WHATWG Server-Sent Events specification](https://html.spec.whatwg.org/multipage/server-sent-events.html).

  ## Buffer cap

  The buffer holds at most `#{@max_buffer}` bytes (8 MiB) while waiting for a blank
  line. Past that, `decode/2` returns
  `{:error, %Pea.Error{type: :protocol, detail: %{reason: :buffer_too_large, length: length, max: max}}, [], decoder}`
  with the buffer dropped.
  """

  @behaviour Pea.API.Decoder

  alias Pea.API.Decoder
  alias Pea.API.SSE.Event
  alias Pea.Error

  @enforce_keys [:buffer]
  defstruct buffer: <<>>, events_decoded: 0, bytes_decoded: 0

  @typedoc "The decoder state."
  @type t :: %__MODULE__{
          buffer: binary(),
          events_decoded: non_neg_integer(),
          bytes_decoded: non_neg_integer()
        }

  @doc """
  Returns a decoder with an empty buffer.

  ## Examples

      iex> Pea.API.SSE.Decoder.new().events_decoded
      0
  """
  @spec new() :: t()
  def new, do: %__MODULE__{buffer: <<>>}

  @doc """
  Decodes any complete events in `data` and buffers the rest.

  ## Examples

      iex> {:ok, [event], _decoder} =
      ...>   Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), "event: ping\\ndata: {}\\n\\n")
      iex> {event.type, event.data}
      {"ping", "{}"}

      iex> {:ok, [], decoder} =
      ...>   Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), "event: ping\\ndata: {")
      iex> {:ok, [event], _decoder} = Pea.API.SSE.Decoder.decode(decoder, "}\\n\\n")
      iex> event.data
      "{}"
  """
  @impl Pea.API.Decoder
  @spec decode(t(), binary()) :: {:ok, [Event.t()], t()} | {:error, Error.t(), [], t()}
  def decode(%__MODULE__{} = decoder, data) when is_binary(data) do
    buffer = decoder.buffer <> normalize_newlines(data)

    decoder = %{decoder | bytes_decoded: decoder.bytes_decoded + byte_size(data)}

    if byte_size(buffer) > @max_buffer do
      reason = {:buffer_too_large, %{length: byte_size(buffer), max: @max_buffer}}

      {
        :error,
        Decoder.protocol_error(reason),
        [],
        %{decoder | buffer: <<>>}
      }
    else
      take_events(%{decoder | buffer: buffer}, [])
    end
  end

  defp normalize_newlines(data) do
    data |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")
  end

  defp take_events(decoder, acc) do
    case :binary.split(decoder.buffer, "\n\n") do
      [_incomplete] ->
        {:ok, Enum.reverse(acc), decoder}

      [block, rest] ->
        decoder = %{decoder | buffer: rest}

        case parse_block(block) do
          {:ok, event} ->
            decoder = %{decoder | events_decoded: decoder.events_decoded + 1}
            take_events(decoder, [event | acc])

          :skip ->
            take_events(decoder, acc)
        end
    end
  end

  @doc """
  Returns the trailing event the server left unterminated, or `[]`.

  ## Examples

      iex> {:ok, [], decoder} =
      ...>   Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), ~s(event: message_delta\\ndata: {"a":1}))
      iex> {[event], _decoder} = Pea.API.SSE.Decoder.flush(decoder)
      iex> {event.type, event.data}
      {"message_delta", ~s({"a":1})}
  """
  @impl Pea.API.Decoder
  @spec flush(t()) :: {[Event.t()], t()}
  def flush(%__MODULE__{buffer: buffer} = decoder) do
    case parse_block(buffer) do
      {:ok, event} ->
        {[event], %{decoder | buffer: <<>>, events_decoded: decoder.events_decoded + 1}}

      :skip ->
        {[], %{decoder | buffer: <<>>}}
    end
  end

  defp parse_block(block) do
    fields =
      block
      |> String.split("\n")
      |> Enum.reduce(%{type: nil, data: []}, &parse_line/2)

    case fields.data do
      [] -> :skip
      data -> {:ok, %Event{type: fields.type, data: data |> Enum.reverse() |> Enum.join("\n")}}
    end
  end

  # A leading colon is a comment
  defp parse_line(":" <> _comment, fields), do: fields

  defp parse_line(line, fields) do
    case :binary.split(line, ":") do
      [field, value] -> put_field(fields, field, strip_leading_space(value))
      [field] -> put_field(fields, field, "")
    end
  end

  defp put_field(fields, "event", value), do: %{fields | type: value}
  defp put_field(fields, "data", value), do: %{fields | data: [value | fields.data]}
  defp put_field(fields, "id", _value), do: fields
  defp put_field(fields, "retry", _value), do: fields
  defp put_field(fields, _unknown, _value), do: fields

  defp strip_leading_space(" " <> value), do: value
  defp strip_leading_space(value), do: value
end
