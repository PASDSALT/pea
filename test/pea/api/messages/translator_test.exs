defmodule Pea.API.Messages.TranslatorTest do
  @moduledoc """
  The shared Messages translator, driven by hand-written payloads.

  Against a `Pea.API.LocalMessages` model and `Pea.API.LocalMessages.Errors`,
  which is a choice about which service's vocabulary the `error`-event assertions
  speak rather than a claim that this module belongs to one server. Every Messages
  provider reads its bytes through this code, and that is asserted where it can be
  asserted honestly: `Pea.API.LocalMessages.FixturesTest` runs captured local
  responses through this translator and through a splitter written from the spec,
  which is evidence a hand-written payload cannot be.

  `:errors` is passed because `Pea.API.Messages.Translator.new/2` requires it. There
  is no default, so this file naming `LocalMessages.Errors` is the same decision
  `Pea.API.LocalMessages.translator/1` makes, made once here.
  """

  use ExUnit.Case, async: true

  alias Pea.{Content, Error}
  alias Pea.API.LocalMessages.Errors
  alias Pea.API.Messages.Translator
  alias Pea.API.SSE
  alias Pea.API.SSE.Decoder

  doctest Translator

  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")
  @timestamp ~U[2026-08-06 00:00:00Z]

  defp translator, do: Translator.new(@model, errors: Errors, timestamp: @timestamp)

  # Payload maps go in and are pushed through real SSE bytes and the real decoder on
  # the way, matching the Bedrock translator test's discipline. Hand-building
  # %SSE.Event{} structs would test the translator against a shape nothing produces;
  # this way a change to either side of the framing shows up here.
  defp events(payloads) do
    body =
      Enum.map_join(payloads, fn payload ->
        "event: #{payload["type"]}\ndata: #{JSON.encode!(payload)}\n\n"
      end)

    {:ok, decoded, decoder} = Decoder.decode(Decoder.new(), body)
    assert decoder.buffer == <<>>

    decoded
  end

  defp translate(payloads, state \\ nil) do
    {:ok, emitted, state} = Translator.translate(state || translator(), events(payloads))
    {emitted, state}
  end

  defp start_payload(usage \\ %{"input_tokens" => 10, "output_tokens" => 1}) do
    %{
      "type" => "message_start",
      "message" => %{"id" => "msg_01", "role" => "assistant", "usage" => usage}
    }
  end

  defp text_stream(fragments, opts \\ []) do
    stop_reason = Keyword.get(opts, :stop_reason, "end_turn")

    [
      start_payload(),
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      }
    ] ++
      Enum.map(fragments, fn fragment ->
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => fragment}
        }
      end) ++
      [
        %{"type" => "content_block_stop", "index" => 0},
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => stop_reason},
          "usage" => %{"output_tokens" => 5}
        },
        %{"type" => "message_stop"}
      ]
  end

  describe "text blocks" do
    test "every block has a real start frame, unlike Bedrock" do
      # Bedrock sends no contentBlockStart for text, so its translator synthesises
      # one from the first delta. Here the frame is real and carries the block's type.
      {emitted, state} = translate(text_stream(["Hello", " world"]))

      assert emitted == [
               {:text_start, 0},
               {:text_delta, 0, "Hello"},
               {:text_delta, 0, " world"},
               {:text_end, 0, "Hello world"}
             ]

      # The terminal event is finish/2's to emit, not translate/2's: message_stop
      # carries no stop reason of its own, so there is nothing to decide here.
      assert {:message_end, :stop, _message} = Translator.finish(state)
    end

    test "deltas concatenate to the message's text" do
      {emitted, state} = translate(text_stream(["Rec", "ursion ", "is"]))

      deltas = for {:text_delta, 0, delta} <- emitted, do: delta
      assert IO.iodata_to_binary(deltas) == "Recursion is"
      assert Pea.Message.text(Translator.message(state)) == "Recursion is"
    end

    test "the end event's text equals the message's text" do
      {emitted, state} = translate(text_stream(["a", "b"]))

      assert {:text_end, 0, text} = List.last(emitted)
      assert text == Pea.Message.text(Translator.message(state))
    end

    test "an empty content_block_start emits a start with no text" do
      payloads = [
        start_payload(),
        %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "text", "text" => ""}
        },
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, state} = translate(payloads)
      assert emitted == [{:text_start, 0}, {:text_end, 0, ""}]
      assert Translator.message(state).content == [%Content.Text{text: ""}]
    end

    test "two text blocks keep separate indices in wire order" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "text", "text" => ""}),
        text_delta(0, "first"),
        %{"type" => "content_block_stop", "index" => 0},
        block_start(1, %{"type" => "text", "text" => ""}),
        text_delta(1, "second"),
        %{"type" => "content_block_stop", "index" => 1}
      ]

      {emitted, state} = translate(payloads)

      assert {:text_end, 0, "first"} in emitted
      assert {:text_end, 1, "second"} in emitted
      assert Enum.map(Translator.message(state).content, & &1.text) == ["first", "second"]
    end

    test "Pea's index is assigned on first appearance, not taken from the wire" do
      # The guarantee to subscribers is that index runs 0..n-1 over the finished
      # message's content list. A real service's index is well-behaved today; that promise
      # should not depend on it staying so.
      payloads = [
        start_payload(),
        block_start(7, %{"type" => "text", "text" => ""}),
        text_delta(7, "seven"),
        %{"type" => "content_block_stop", "index" => 7}
      ]

      {emitted, _state} = translate(payloads)
      assert emitted == [{:text_start, 0}, {:text_delta, 0, "seven"}, {:text_end, 0, "seven"}]
    end
  end

  describe "tool calls" do
    test "assembles a call from its start, fragments and stop" do
      {emitted, state} = translate(tool_stream())

      assert {:toolcall_start, 0} = Enum.at(emitted, 0)

      fragments = for {:toolcall_delta, 0, fragment} <- emitted, do: fragment
      assert IO.iodata_to_binary(fragments) == ~s({"city": "Melbourne"})

      assert {:toolcall_end, 0, %Content.ToolCall{} = call} = Enum.at(emitted, -1)
      assert call.id == "toolu_01"
      assert call.name == "get_weather"

      # Parsed exactly once, at the stop: the fragments are only valid concatenated.
      assert call.arguments == %{"city" => "Melbourne"}
      assert Translator.message(state).content == [call]
    end

    test "an unparseable argument string becomes an empty map rather than an error" do
      # The bytes came from a language model, so malformed JSON happens under normal
      # operation — and the tool layer validates against the schema next anyway.
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "tool_use", "id" => "toolu_01", "name" => "read"}),
        json_delta(0, ~s({"path": )),
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, _state} = translate(payloads)
      assert {:toolcall_end, 0, call} = Enum.at(emitted, -1)
      assert call.arguments == %{}
    end

    test "arguments that decode to a non-map become an empty map" do
      # A model that emits "null" or "[]" would otherwise put a non-map where every
      # consumer expects a map.
      for json <- ["null", "[]", ~s("a string")] do
        payloads = [
          start_payload(),
          block_start(0, %{"type" => "tool_use", "id" => "toolu_01", "name" => "read"}),
          json_delta(0, json),
          %{"type" => "content_block_stop", "index" => 0}
        ]

        {emitted, _state} = translate(payloads)
        assert {:toolcall_end, 0, call} = Enum.at(emitted, -1)
        assert call.arguments == %{}, "#{json} should not survive as arguments"
      end
    end

    test "an empty fragment emits no delta event" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "tool_use", "id" => "toolu_01", "name" => "read"}),
        json_delta(0, ""),
        json_delta(0, "{}")
      ]

      {emitted, _state} = translate(payloads)
      assert Enum.count(emitted, &match?({:toolcall_delta, _index, _fragment}, &1)) == 1
    end

    test "a tool_use block missing its id is recorded as unknown, not as a call" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "tool_use", "name" => "read"}),
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, state} = translate(payloads)
      assert emitted == []

      # A call whose id is unknown cannot be answered, so it must not appear as one.
      assert Translator.message(state).content == []
    end

    test "an input_json_delta with no open block is fatal" do
      # The block start is where the id comes from. Continuing would produce a
      # tool_result naming an id the model never issued, which is a 400 one request
      # later, in a place that does not name the real problem.
      payloads = [start_payload(), json_delta(0, ~s({"a":1}))]

      assert {:error, error, state} = Translator.translate(translator(), events(payloads))
      assert error.type == :protocol
      assert error.detail.content_block_index == 0

      # Recorded in the state, so finish/1 reports the same failure rather than a
      # generic truncation.
      assert {:error, :error, _partial, finished} = Translator.finish(state)
      assert finished.type == :protocol
      assert finished.message == error.message
    end

    test "text and a tool call in one turn keep their own indices" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "text", "text" => ""}),
        text_delta(0, "Checking."),
        %{"type" => "content_block_stop", "index" => 0},
        block_start(1, %{"type" => "tool_use", "id" => "toolu_01", "name" => "get_weather"}),
        json_delta(1, "{}"),
        %{"type" => "content_block_stop", "index" => 1},
        message_delta("tool_use")
      ]

      {_emitted, state} = translate(payloads)
      message = Translator.message(state)

      assert [%Content.Text{}, %Content.ToolCall{}] = message.content
      assert message.stop_reason == :tool_use
    end
  end

  describe "thinking blocks" do
    test "assembles thinking text and stores its signature without emitting it" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "thinking", "thinking" => ""}),
        thinking_delta(0, "Step one. "),
        thinking_delta(0, "Step two."),
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "signature_delta", "signature" => "sig-abc"}
        },
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, state} = translate(payloads)

      assert emitted == [
               {:thinking_start, 0},
               {:thinking_delta, 0, "Step one. "},
               {:thinking_delta, 0, "Step two."},
               {:thinking_end, 0, "Step one. Step two."}
             ]

      # The signature is not content: it is the token that lets this block be sent
      # back on a later request. Stored, never emitted.
      assert [%Content.Thinking{} = thinking] = Translator.message(state).content
      assert thinking.signature == "sig-abc"
      assert thinking.thinking == "Step one. Step two."
      refute thinking.redacted?
    end

    test "a redacted block arrives whole, stored as sent, and flagged" do
      data = Base.encode64(<<0, 1, 2, 255>>)

      payloads = [
        start_payload(),
        block_start(0, %{"type" => "redacted_thinking", "data" => data}),
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, state} = translate(payloads)
      assert emitted == [{:thinking_start, 0}, {:thinking_end, 0, data}]

      assert [%Content.Thinking{redacted?: true, thinking: ^data}] =
               Translator.message(state).content
    end

    test "a signature for a block that does not exist is ignored" do
      payloads = [
        start_payload(),
        %{
          "type" => "content_block_delta",
          "index" => 3,
          "delta" => %{"type" => "signature_delta", "signature" => "orphan"}
        }
      ]

      # Nothing to authenticate, so nothing to do — and certainly not a reason to end
      # a stream that is otherwise fine.
      assert {emitted, state} = translate(payloads)
      assert emitted == []
      assert Translator.message(state).content == []
    end

    test "a signature for a text block is ignored rather than stored" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "text", "text" => ""}),
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "signature_delta", "signature" => "wrong-block"}
        },
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {_emitted, state} = translate(payloads)
      assert [%Content.Text{}] = Translator.message(state).content
    end
  end

  describe "orphaned deltas" do
    test "a text delta for an unstarted block opens it leniently" do
      # Lenient because Pea.API.SSE.Decoder deliberately *skips* an event it cannot parse rather
      # than killing the stream, so a dropped content_block_start is reachable through
      # a path this library chose to make survivable. Recovering the text is the
      # pay-off for that choice.
      payloads = [start_payload(), text_delta(0, "recovered")]

      {emitted, state} = translate(payloads)
      assert emitted == [{:text_start, 0}, {:text_delta, 0, "recovered"}]
      assert Pea.Message.text(Translator.message(state)) == "recovered"
    end

    test "a thinking delta for an unstarted block opens it leniently too" do
      payloads = [start_payload(), thinking_delta(0, "unheralded")]

      {emitted, state} = translate(payloads)
      assert emitted == [{:thinking_start, 0}, {:thinking_delta, 0, "unheralded"}]
      assert [%Content.Thinking{thinking: "unheralded"}] = Translator.message(state).content
    end

    test "a text delta for a block of the wrong type is dropped, not appended" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "tool_use", "id" => "toolu_01", "name" => "read"}),
        text_delta(0, "not text")
      ]

      {emitted, state} = translate(payloads)
      assert emitted == [{:toolcall_start, 0}]

      # Appending would put prose in the tool call's argument JSON.
      assert [%Content.ToolCall{arguments: %{}}] = Translator.message(state).content
    end
  end

  describe "stop reasons" do
    test "maps every documented reason" do
      reasons = %{
        "end_turn" => :stop,
        "stop_sequence" => :stop,
        "max_tokens" => :max_tokens,
        "model_context_window_exceeded" => :context_overflow,
        "tool_use" => :tool_use,
        "refusal" => :refusal
      }

      for {raw, expected} <- reasons do
        {_emitted, state} = translate([start_payload(), message_delta(raw)])

        assert Translator.message(state).stop_reason == expected, "#{raw} mapped wrongly"

        # The wire string survives too, so a new reason is diagnosable from a log
        # without a Pea release.
        assert Translator.message(state).raw_stop_reason == raw
      end
    end

    # pause_turn is real but unmapped: it only arises from server-side tools, which
    # Pea never declares, so it lands in the same bucket as a reason that does not
    # exist yet.
    for raw <- ["brand_new_reason", "pause_turn"] do
      test "#{raw} is :error, with the raw string kept" do
        {_emitted, state} = translate([start_payload(), message_delta(unquote(raw))])
        message = Translator.message(state)

        assert message.stop_reason == :error
        assert message.raw_stop_reason == unquote(raw)
      end
    end

    test "a refusal is a done, not an error" do
      # The request was valid, the response arrived on a 200, and the tokens are
      # billed. A caller treating it as a transport failure retries and pays twice for
      # the same answer.
      {_emitted, state} = translate(text_stream(["I won't"], stop_reason: "refusal"))

      assert {:message_end, :refusal, message} = Translator.finish(state)
      assert message.raw_stop_reason == "refusal"
      assert message.error == nil
    end

    test "stop_details is not carried onto the message" do
      # There is no field for it, and adding one to Pea.Message.Assistant for a
      # single provider's single case is what the shared vocabulary exists to prevent.
      payloads = [
        start_payload(),
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "refusal", "stop_details" => %{"category" => "cyber"}},
          "usage" => %{"output_tokens" => 3}
        }
      ]

      {_emitted, state} = translate(payloads)
      refute inspect(Translator.message(state)) =~ "cyber"
    end

    test "the last message_delta's stop reason wins" do
      payloads = [start_payload(), message_delta("max_tokens"), message_delta("end_turn")]

      {_emitted, state} = translate(payloads)
      assert Translator.message(state).stop_reason == :stop
    end

    test "a message_delta with usage but no stop reason still records the usage" do
      payloads = [
        start_payload(),
        %{"type" => "message_delta", "usage" => %{"output_tokens" => 42}}
      ]

      {_emitted, state} = translate(payloads)
      message = Translator.message(state)

      assert message.usage.output == 42
      assert message.stop_reason == :pending
    end
  end

  describe "usage, which is cumulative and must never be summed" do
    test "merges last-wins per key across message_start and every message_delta" do
      # Summing is the obvious implementation and it double-counts every input and
      # cache token on every request. This is the one trap this module exists for.
      payloads = [
        start_payload(%{
          "input_tokens" => 100,
          "output_tokens" => 1,
          "cache_read_input_tokens" => 20,
          "cache_creation_input_tokens" => 5
        }),
        %{
          "type" => "message_delta",
          "delta" => %{},
          "usage" => %{
            "input_tokens" => 100,
            "output_tokens" => 30,
            "cache_read_input_tokens" => 20,
            "cache_creation_input_tokens" => 5
          }
        },
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{
            "input_tokens" => 100,
            "output_tokens" => 55,
            "cache_read_input_tokens" => 20,
            "cache_creation_input_tokens" => 5
          }
        }
      ]

      {_emitted, state} = translate(payloads)
      usage = Translator.message(state).usage

      # Not 300. Not 3 × anything.
      assert usage.input == 100
      assert usage.cache_read == 20
      assert usage.cache_write == 5

      # The running total replaces its predecessor, so the last one is the answer.
      assert usage.output == 55
    end

    test "a key absent from a later frame keeps its earlier value" do
      # Which is why the merge is over the raw wire map rather than over a rebuilt
      # Pea.Usage — the latter would revert an unmentioned key to zero.
      payloads = [
        start_payload(%{"input_tokens" => 100, "cache_read_input_tokens" => 20}),
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{"output_tokens" => 7}
        }
      ]

      {_emitted, state} = translate(payloads)
      usage = Translator.message(state).usage

      assert usage.input == 100
      assert usage.cache_read == 20
      assert usage.output == 7
    end

    test "usage is nil when no frame carried any" do
      # An absent usage and a usage of all zeroes are different facts, and only the
      # first should be believed.
      payloads = [
        %{"type" => "message_start", "message" => %{"id" => "msg_01"}},
        %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}}
      ]

      {_emitted, state} = translate(payloads)
      assert Translator.message(state).usage == nil
    end

    test "a negative or non-integer count is treated as zero" do
      payloads = [
        start_payload(%{"input_tokens" => -5, "output_tokens" => "many"}),
        %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}}
      ]

      {_emitted, state} = translate(payloads)
      usage = Translator.message(state).usage

      assert usage.input == 0
      assert usage.output == 0
    end

    test "carries reasoning tokens when they are reported" do
      payloads = [
        start_payload(%{"input_tokens" => 10, "reasoning_output_tokens" => 40}),
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{"output_tokens" => 60}
        }
      ]

      {_emitted, state} = translate(payloads)
      assert Translator.message(state).usage.reasoning == 40
    end
  end

  describe "mid-stream errors on an already-200 response" do
    test "an error event takes the type its code maps to" do
      payloads = [
        start_payload(),
        %{
          "type" => "error",
          "error" => %{"type" => "server_error", "message" => "Overloaded"}
        }
      ]

      assert {:error, error, state} = Translator.translate(translator(), events(payloads))

      # The same type an eventstream framing's exception frame produces, so a caller
      # matching on the type does not have to know which provider it is talking to.
      assert error.type == :server_error
      assert error.provider_code == "server_error"
      assert error.message == "Overloaded"

      assert {:error, :error, _partial, _error} = Translator.finish(state)
    end

    test "an unrecognised error type is a :stream_exception with the raw string" do
      payloads = [
        start_payload(),
        %{"type" => "error", "error" => %{"type" => "brand_new", "message" => "hm"}}
      ]

      assert {:error, error, _state} = Translator.translate(translator(), events(payloads))
      assert error.type == :stream_exception
      assert error.provider_code == "brand_new"
    end

    test "an error event with no error object still produces a usable message" do
      payloads = [start_payload(), %{"type" => "error"}]

      assert {:error, error, _state} = Translator.translate(translator(), events(payloads))
      assert error.type == :stream_exception
      assert error.message != nil
    end

    test "the text that arrived before the error survives on the partial" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "text", "text" => ""}),
        text_delta(0, "half an answ"),
        %{"type" => "error", "error" => %{"type" => "server_error", "message" => "boom"}}
      ]

      assert {:error, _error, state} = Translator.translate(translator(), events(payloads))
      assert {:error, :error, partial, error} = Translator.finish(state)

      # Real tokens, really billed.
      assert Pea.Message.text(partial) == "half an answ"
      assert Pea.Message.text(error.partial) == "half an answ"
    end

    test "translation stops at the first failure rather than continuing" do
      payloads = [
        start_payload(),
        %{"type" => "error", "error" => %{"type" => "server_error", "message" => "boom"}},
        block_start(0, %{"type" => "text", "text" => ""}),
        text_delta(0, "should never be seen")
      ]

      assert {:error, _error, state} = Translator.translate(translator(), events(payloads))
      assert Pea.Message.text(Translator.message(state)) == ""
    end
  end

  describe "events it must not die on" do
    test "ping carries nothing and produces nothing" do
      {emitted, _state} = translate([start_payload(), %{"type" => "ping"}])
      assert emitted == []
    end

    test "message_stop produces nothing, since the stop reason came before it" do
      {emitted, _state} = translate([start_payload(), %{"type" => "message_stop"}])
      assert emitted == []
    end

    test "an event type it has never heard of is ignored" do
      # A service adds members to these unions without warning, and a translator that
      # treats a novel one as fatal turns a service upgrade into an outage.
      {emitted, state} = translate([start_payload(), %{"type" => "message_reheated"}])
      assert emitted == []
      assert Translator.message(state).error == nil
    end

    test "an unknown delta shape is ignored" do
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "text", "text" => ""}),
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "citations_delta", "citation" => %{}}
        },
        %{"type" => "content_block_stop", "index" => 0}
      ]

      {emitted, _state} = translate(payloads)
      assert emitted == [{:text_start, 0}, {:text_end, 0, ""}]
    end

    test "an unknown block type swallows its own deltas rather than leaking them" do
      # server_tool_use and web_search_tool_result land here: real blocks Pea does not
      # model yet. Recorded as :unknown so their deltas are not mistaken for text.
      payloads = [
        start_payload(),
        block_start(0, %{"type" => "server_tool_use", "id" => "srvtoolu_1", "name" => "search"}),
        text_delta(0, "leaked"),
        %{"type" => "content_block_stop", "index" => 0},
        message_delta("end_turn")
      ]

      {emitted, state} = translate(payloads)
      assert emitted == []
      assert Translator.message(state).content == []
    end

    test "a content_block_stop for a block that never started is ignored" do
      {emitted, _state} =
        translate([start_payload(), %{"type" => "content_block_stop", "index" => 9}])

      assert emitted == []
    end

    test "an event whose index is missing is treated as index 0" do
      payloads = [
        start_payload(),
        %{"type" => "content_block_start", "content_block" => %{"type" => "text", "text" => ""}},
        %{
          "type" => "content_block_delta",
          "delta" => %{"type" => "text_delta", "text" => "no index"}
        }
      ]

      {emitted, _state} = translate(payloads)
      assert emitted == [{:text_start, 0}, {:text_delta, 0, "no index"}]
    end

    test "message_start with no message object does not crash" do
      {emitted, state} = translate([%{"type" => "message_start"}])
      assert emitted == []
      assert Translator.message(state).request_id == nil
    end
  end

  describe "data that is not a JSON object" do
    test "is a :protocol error, carrying a byte count rather than the bytes" do
      # The protocol changed or something in the path corrupted it; either way,
      # continuing would invent content.
      event = %SSE.Event{type: "content_block_delta", data: "not json at all"}

      assert {:error, error, _state} = Translator.translate(translator(), [event])
      assert error.type == :protocol
      assert error.detail.data_bytes == byte_size("not json at all")
      assert error.detail.event_type == "content_block_delta"

      refute inspect(error) =~ "not json at all"
    end

    test "a JSON array is rejected the same way as a non-JSON payload" do
      event = %SSE.Event{type: "ping", data: "[1,2,3]"}

      assert {:error, error, _state} = Translator.translate(translator(), [event])
      assert error.type == :protocol
    end
  end

  describe "the payload's own type beats the SSE event field" do
    test "dispatch follows the body when the header field disagrees" do
      # They agree in every observed response. Where a proxy rewrites or drops the
      # header field, the body still knows what it is.
      event = %SSE.Event{
        type: "something_a_proxy_invented",
        data:
          JSON.encode!(%{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}})
      }

      {:ok, emitted, state} = Translator.translate(translator(), [event])
      assert emitted == []
      assert Translator.message(state).stop_reason == :stop
    end

    test "falls back to the header field when the body has no type" do
      event = %SSE.Event{type: "ping", data: "{}"}

      assert {:ok, [], _state} = Translator.translate(translator(), [event])
    end
  end

  describe "finish/2" do
    test "a stream that never sent a stop reason is truncated, not done" do
      {_emitted, state} =
        translate([
          start_payload(),
          block_start(0, %{"type" => "text", "text" => ""}),
          text_delta(0, "cut short")
        ])

      assert {:error, :error, partial, error} = Translator.finish(state)

      # Reported as :truncated rather than as a :message_end with no stop reason, so a
      # truncated response cannot be mistaken for a complete one.
      assert error.type == :truncated
      assert error.detail.blocks == 1
      assert Pea.Message.text(partial) == "cut short"
    end

    test "a forced error wins over a stop reason that did arrive" do
      {_emitted, state} = translate(text_stream(["all of it"]))
      forced = Error.new(:aborted, message: "cancelled")

      assert {:error, :aborted, partial, error} = Translator.finish(state, forced)

      # Cancellation is not a reason to discard tokens already billed for.
      assert Pea.Message.text(partial) == "all of it"
      assert partial.stop_reason == :aborted
      assert Pea.Message.text(error.partial) == "all of it"
    end

    test "a forced non-abort error is :error, not :aborted" do
      {_emitted, state} = translate(text_stream(["hi"]))
      forced = Error.new(:transport, message: "socket closed")

      assert {:error, :error, partial, _error} = Translator.finish(state, forced)
      assert partial.stop_reason == :error
    end

    test "the partial and the error point at each other" do
      {_emitted, state} = translate([start_payload()])

      assert {:error, :error, message, error} = Translator.finish(state)

      # A subscriber matching only the error still has the tokens; one matching only
      # the message still has the reason it stopped. The message's copy has no
      # :partial, which is what keeps this from being an infinitely nested structure.
      assert message.error.type == error.type
      assert message.error.message == error.message
      assert message.error.partial == nil
      assert error.partial == message
    end

    test "a forced error with no request id takes the translator's" do
      state = Translator.put_request_id(translator(), "req-from-header")
      {_emitted, state} = translate([start_payload()], state)
      forced = Error.new(:aborted, message: "cancelled")

      assert {:error, :aborted, _partial, error} = Translator.finish(state, forced)
      assert error.request_id == "req-from-header"
    end

    test "a forced error keeps its own request id when it has one" do
      {_emitted, state} = translate([start_payload()])
      forced = Error.new(:http, message: "no", request_id: "req-from-header")

      assert {:error, :error, _partial, error} = Translator.finish(state, forced)
      assert error.request_id == "req-from-header"
    end

    test "blocks that never closed still appear on the message" do
      # A truncated answer is worth more than no answer, as long as stop_reason says
      # it was truncated.
      {_emitted, state} =
        translate([
          start_payload(),
          block_start(0, %{"type" => "text", "text" => ""}),
          text_delta(0, "unterminated")
        ])

      assert {:error, :error, partial, _error} = Translator.finish(state)
      assert [%Content.Text{text: "unterminated"}] = partial.content
    end
  end

  describe "the request id" do
    test "comes from the header" do
      state = Translator.put_request_id(translator(), "req-from-header")
      {_emitted, state} = translate([start_payload()], state)

      assert Translator.message(state).request_id == "req-from-header"
    end

    test "is nil without a header, even when message_start carries an id" do
      {_emitted, state} = translate([start_payload()])
      assert Translator.message(state).request_id == nil
    end
  end

  describe "incremental feeding" do
    test "one event at a time produces the same events as all at once" do
      payloads = text_stream(["Rec", "ursion"])

      {batched, batched_state} = translate(payloads)

      {incremental, incremental_state} =
        Enum.reduce(payloads, {[], translator()}, fn payload, {acc, state} ->
          {:ok, emitted, state} = Translator.translate(state, events([payload]))
          {acc ++ emitted, state}
        end)

      assert incremental == batched
      assert Translator.message(incremental_state) == Translator.message(batched_state)
    end

    test "an empty event list is a no-op" do
      state = translator()
      assert {:ok, [], ^state} = Translator.translate(state, [])
    end
  end

  describe "message/1 attribution" do
    test "carries the model and provider" do
      {_emitted, state} = translate(text_stream(["hi"]))
      message = Translator.message(state)

      # So a caller holding only the message can tell which provider served it.
      assert message.model == @model.id
      assert message.provider == "local_messages"
    end

    test "uses the injected timestamp, which is when the stream started" do
      {_emitted, state} = translate(text_stream(["hi"]))
      assert Translator.message(state).timestamp == @timestamp
    end

    test "is a snapshot mid-stream, complete at the end" do
      {_emitted, state} =
        translate([start_payload(), block_start(0, %{"type" => "text"}), text_delta(0, "part")])

      snapshot = Translator.message(state)
      assert Pea.Message.text(snapshot) == "part"
      assert snapshot.stop_reason == :pending
    end
  end

  # Payload helpers, kept at the bottom: they are noise next to the claims above.

  defp block_start(index, content_block) do
    %{"type" => "content_block_start", "index" => index, "content_block" => content_block}
  end

  defp text_delta(index, text) do
    %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "text_delta", "text" => text}
    }
  end

  defp thinking_delta(index, text) do
    %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "thinking_delta", "thinking" => text}
    }
  end

  defp json_delta(index, fragment) do
    %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "input_json_delta", "partial_json" => fragment}
    }
  end

  defp message_delta(stop_reason) do
    %{
      "type" => "message_delta",
      "delta" => %{"stop_reason" => stop_reason},
      "usage" => %{"output_tokens" => 5}
    }
  end

  defp tool_stream do
    [
      start_payload(),
      block_start(0, %{"type" => "tool_use", "id" => "toolu_01", "name" => "get_weather"}),
      json_delta(0, ~s({"city":)),
      json_delta(0, ~s( "Melbourne"})),
      %{"type" => "content_block_stop", "index" => 0}
    ]
  end
end
