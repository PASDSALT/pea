defmodule Pea.API.SSE.DecoderTest do
  use ExUnit.Case, async: true

  alias Pea.API.SSE.Decoder

  doctest Decoder
  doctest Pea.Test.SSE

  # Feeds a whole body one byte at a time. The point of the buffering design is that
  # this must produce exactly what feeding it whole does, so most tests below run
  # through here rather than through decode/2 directly.
  defp decode_byte_at_a_time(body) do
    body
    |> :binary.bin_to_list()
    |> Enum.reduce({[], Decoder.new()}, fn byte, {events, decoder} ->
      {:ok, new_events, decoder} = Decoder.decode(decoder, <<byte>>)
      {events ++ new_events, decoder}
    end)
  end

  defp decode_whole(body) do
    {:ok, events, decoder} = Decoder.decode(Decoder.new(), body)
    {events, decoder}
  end

  describe "decode/2" do
    test "returns each complete event and buffers a partial one" do
      body = "event: message_start\ndata: {\"a\":1}\n\nevent: ping\ndata: {"

      assert {:ok, [event], decoder} = Decoder.decode(Decoder.new(), body)
      assert event.type == "message_start"
      assert event.data == ~s({"a":1})

      # The second event's bytes are held, not guessed at.
      assert decoder.buffer == "event: ping\ndata: {"
      assert decoder.events_decoded == 1
    end

    test "yields several events from one chunk in order" do
      body =
        Enum.map_join(["a", "b", "c"], fn type -> "event: #{type}\ndata: {}\n\n" end)

      assert {:ok, events, _decoder} = Decoder.decode(Decoder.new(), body)
      assert Enum.map(events, & &1.type) == ["a", "b", "c"]
    end

    # The claim the whole design exists for: chunk boundaries and event boundaries
    # are unrelated, and no caller can tell how the bytes arrived.
    test "is event-identical byte-at-a-time and whole" do
      body = """
      event: message_start
      data: {"type":"message_start","message":{"id":"msg_1"}}

      event: content_block_delta
      data: {"type":"content_block_delta","index":0,"delta":{"text":"hi"}}

      event: message_stop
      data: {"type":"message_stop"}

      """

      {whole, _} = decode_whole(body)
      {dribbled, _} = decode_byte_at_a_time(body)

      assert whole == dribbled
      assert length(whole) == 3
    end

    test "counts bytes fed rather than bytes consumed" do
      {:ok, [], decoder} = Decoder.decode(Decoder.new(), "event: ping\n")
      {:ok, [_event], decoder} = Decoder.decode(decoder, "data: {}\n\n")

      assert decoder.bytes_decoded == byte_size("event: ping\ndata: {}\n\n")
      assert decoder.buffer == <<>>
    end
  end

  describe "the field grammar" do
    test "accumulates repeated data lines joined with a newline" do
      # Anthropic sends one data line per event, but the spec allows more and a
      # decoder that dropped the second would produce invalid JSON with no clue why.
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), "event: x\ndata: {\"a\":\ndata: 1}\n\n")

      assert event.data == "{\"a\":\n1}"
    end

    test "takes the last event field when it is repeated" do
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), "event: first\nevent: second\ndata: {}\n\n")

      assert event.type == "second"
    end

    test "strips exactly one leading space, keeping meaningful indentation" do
      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), "data:   spaced\n\n")
      assert event.data == "  spaced"
    end

    test "handles a field with no space after the colon" do
      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), "event:ping\ndata:{}\n\n")
      assert {event.type, event.data} == {"ping", "{}"}
    end

    test "treats a value containing colons as one value" do
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), ~s(data: {"url":"https://x.test/a"}\n\n))

      assert event.data == ~s({"url":"https://x.test/a"})
    end

    test "gives a field with no colon an empty value" do
      # `data` alone is a legal empty data line; the event exists with no payload.
      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), "event: x\ndata\n\n")
      assert event.data == ""
    end

    test "leaves type nil when only data was sent" do
      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), "data: {}\n\n")
      assert event.type == nil
    end

    test "ignores id and retry, and anything else it does not know" do
      body = "id: 42\nretry: 3000\nfoo: bar\nevent: x\ndata: {}\n\n"

      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), body)
      assert {event.type, event.data} == {"x", "{}"}
    end
  end

  describe "blocks with nothing in them" do
    test "skips a comment-only block without counting it" do
      assert {:ok, [], decoder} = Decoder.decode(Decoder.new(), ": keepalive\n\n")
      assert decoder.events_decoded == 0
    end

    test "skips an event with a type but no data" do
      # Nothing a translator could do with it, and emitting it would make every
      # translator handle a nil payload.
      assert {:ok, [], _decoder} = Decoder.decode(Decoder.new(), "event: ping\n\n")
    end

    test "skips extra blank lines between events" do
      body = "event: a\ndata: {}\n\n\n\nevent: b\ndata: {}\n\n"

      assert {:ok, events, _decoder} = Decoder.decode(Decoder.new(), body)
      assert Enum.map(events, & &1.type) == ["a", "b"]
    end

    test "skips a comment interleaved with a real event's fields" do
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), "event: x\n: a proxy said hello\ndata: {}\n\n")

      assert event.data == "{}"
    end
  end

  describe "line terminators" do
    test "accepts CRLF" do
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), "event: x\r\ndata: {}\r\n\r\n")

      assert {event.type, event.data} == {"x", "{}"}
    end

    test "accepts a bare CR" do
      assert {:ok, [event], _decoder} = Decoder.decode(Decoder.new(), "event: x\rdata: {}\r\r")
      assert {event.type, event.data} == {"x", "{}"}
    end

    # The reason normalising is safe: a CR inside a JSON string is already escaped
    # as \r, two characters, so there is no raw CR left in a data value to corrupt.
    test "leaves an escaped carriage return in a data value alone" do
      assert {:ok, [event], _decoder} =
               Decoder.decode(Decoder.new(), ~S(data: {"text":"a\r\nb"}) <> "\n\n")

      assert event.data == ~S({"text":"a\r\nb"})
    end

    test "survives a CRLF split across two chunks" do
      {:ok, [], decoder} = Decoder.decode(Decoder.new(), "event: x\ndata: {}\r")
      assert {:ok, [event], _decoder} = Decoder.decode(decoder, "\n\r\n")
      assert event.data == "{}"
    end
  end

  describe "flush/1" do
    test "returns nothing when the server terminated its last event properly" do
      {:ok, [_event], decoder} = Decoder.decode(Decoder.new(), "event: x\ndata: {}\n\n")

      assert {[], decoder} = Decoder.flush(decoder)
      assert decoder.buffer == <<>>
    end

    test "recovers a trailing event and counts it" do
      # This is the case that matters, and message_delta is the event it matters for:
      # it carries the stop reason, so losing it is reported to the caller as a
      # truncated stream. (message_stop, the event actually last on this wire, carries
      # nothing the translator reads.)
      {:ok, [], decoder} = Decoder.decode(Decoder.new(), "event: message_delta\ndata: {\"a\":1}")

      assert {[event], decoder} = Decoder.flush(decoder)
      assert event.data == ~s({"a":1})
      assert decoder.events_decoded == 1
      assert decoder.buffer == <<>>
    end

    test "drops a trailing block with no data and empties the buffer" do
      {:ok, [], decoder} = Decoder.decode(Decoder.new(), ": half a keepalive")

      assert {[], decoder} = Decoder.flush(decoder)
      assert decoder.buffer == <<>>
      assert decoder.events_decoded == 0
    end

    test "is safe on a decoder that was never fed anything" do
      assert {[], _decoder} = Decoder.flush(Decoder.new())
    end
  end

  describe "the size guard" do
    test "fails with a :protocol error once an unterminated event passes the cap" do
      # A server that opens an event and never ends it is otherwise unbounded growth
      # with no natural limit — the buffer only shrinks at a blank line.
      big = "data: " <> String.duplicate("x", 9_000_000)

      assert {:error, error, [], decoder} = Decoder.decode(Decoder.new(), big)

      assert error.type == :protocol
      assert error.message =~ "buffer_too_large"

      # The reason is in the detail as well as the message, because a caller matching
      # on it should not have to parse prose.
      assert error.detail.reason == :buffer_too_large
      assert error.detail.length > error.detail.max

      # Kept empty rather than retained: it is already past the cap and the caller's
      # only correct response is to tear the connection down.
      assert decoder.buffer == <<>>
    end

    test "the partial list is empty on failure, since the cap precedes every event" do
      # A complete event followed by an unterminated one over the cap. The cap is
      # checked on the whole buffer before taking anything from it, so even the event
      # that *would* have decoded is not in the error — which is why the list is
      # documented as provably empty rather than merely empty today.
      data = "event: ping\ndata: {}\n\ndata: " <> String.duplicate("x", 9_000_000)

      assert {:error, _error, [], _decoder} = Decoder.decode(Decoder.new(), data)
    end

    test "does not fire for a large body that keeps terminating its events" do
      # Same total volume, delivered as events. Nothing accumulates, so nothing trips.
      event = "event: x\ndata: " <> String.duplicate("y", 100_000) <> "\n\n"

      {events, decoder} =
        Enum.reduce(1..100, {[], Decoder.new()}, fn _n, {acc, decoder} ->
          {:ok, new_events, decoder} = Decoder.decode(decoder, event)
          {acc ++ new_events, decoder}
        end)

      assert length(events) == 100
      assert decoder.buffer == <<>>
    end
  end

  describe "a whole response body" do
    @body """
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":9}}}

    event: ping
    data: {"type":"ping"}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Recursion"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}

    event: message_stop
    data: {"type":"message_stop"}

    """

    test "decodes to the same events at every chunk size" do
      results =
        for chunk_size <- [1, 3, 7, 512, :whole] do
          {events, decoder} =
            @body
            |> chunks(chunk_size)
            |> Enum.reduce({[], Decoder.new()}, fn chunk, {acc, decoder} ->
              {:ok, new_events, decoder} = Decoder.decode(decoder, chunk)
              {acc ++ new_events, decoder}
            end)

          {trailing, _decoder} = Decoder.flush(decoder)
          {chunk_size, events ++ trailing}
        end

      [{_size, baseline} | others] = results

      for {chunk_size, events} <- others do
        assert events == baseline, "events differed at chunk_size #{inspect(chunk_size)}"
      end

      assert Enum.map(baseline, & &1.type) == [
               "message_start",
               "ping",
               "content_block_start",
               "content_block_delta",
               "content_block_stop",
               "message_delta",
               "message_stop"
             ]
    end

    test "loses the last event without flush/1 when the body is one byte short" do
      short = binary_part(@body, 0, byte_size(@body) - 1)

      {:ok, events, decoder} = Decoder.decode(Decoder.new(), short)
      assert List.last(events).type == "message_delta"

      # Which is why flush/1 exists, and why Pea.API.Request calls it at the end of a
      # body: an event is terminated by the blank line after it, so a body cut one byte
      # short has still delivered its last event whole. Here that event is message_stop
      # and costs nothing; a byte earlier it would be the message_delta carrying the
      # stop reason, and a complete response would report as truncated.
      assert {[recovered], _decoder} = Decoder.flush(decoder)
      assert recovered.type == "message_stop"
    end
  end

  defp chunks(body, :whole), do: [body]

  defp chunks(body, size) when byte_size(body) <= size, do: [body]

  defp chunks(body, size) do
    <<chunk::binary-size(^size), rest::binary>> = body
    [chunk | chunks(rest, size)]
  end
end
