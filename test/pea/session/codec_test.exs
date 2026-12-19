defmodule Pea.Session.CodecTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Pea.Content
  alias Pea.Message
  alias Pea.Session.Codec
  alias Pea.Session.Codec.DecodeError
  alias Pea.Session.Entry

  doctest Pea.Session.Codec

  @haiku "us.anthropic.claude-haiku-4-5-20251001-v1:0"

  describe "encode/1" do
    test "every kind encodes to an object tagged with its type" do
      for {entry, type} <- one_of_each_kind() do
        assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
        assert decoded["type"] == Atom.to_string(type)
        assert decoded["session_id"] == "s1"
        assert decoded["seq"] == 0
      end
    end

    test "an entry encodes to a single line, which is what makes the log JSONL" do
      encoded = tool_result("multi\nline\noutput") |> Codec.encode() |> JSON.encode!()

      refute encoded =~ "\n"
      assert {:ok, decoded} = JSON.decode(encoded)
      assert [%{"type" => "text", "text" => "multi\nline\noutput"}] = decoded["content"]
    end

    test "content blocks carry their own type tag through the message" do
      entry =
        Entry.assistant_message(
          session_id: "s",
          message:
            Message.assistant(
              [
                Content.thinking("hmm", signature: "sig-abc"),
                Content.text("hello"),
                Content.tool_call("c1", "read", %{"path" => "mix.exs"})
              ],
              stop_reason: :tool_use
            )
        )

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()

      assert Enum.map(decoded["message"]["content"], & &1["type"]) ==
               ["thinking", "text", "tool_call"]
    end

    # Anthropic models reject a tool call following thinking whose signature was
    # not returned verbatim, so this is the field that makes a replayed log valid.
    test "a thinking signature survives encoding" do
      entry =
        Entry.assistant_message(
          session_id: "s",
          message: Message.assistant([Content.thinking("reasoning", signature: "sig-xyz")], [])
        )

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert [block] = decoded["message"]["content"]
      assert block["signature"] == "sig-xyz"
      assert block["thinking"] == "reasoning"
    end

    test "the role tag rides on the wrapped message" do
      user = Entry.user_message(session_id: "s", message: Message.user("hi"))
      assistant = Entry.assistant_message(session_id: "s", message: Message.assistant([], []))

      assert Codec.encode(user)["message"]["role"] == "user"
      assert Codec.encode(assistant)["message"]["role"] == "assistant"
    end

    test "an image block base64s its bytes rather than raising on them" do
      png = <<137, 80, 78, 71, 13, 10, 26, 10>>

      entry =
        Entry.user_message(
          session_id: "s",
          message: Message.user([Content.image(png, "image/png")])
        )

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert [block] = decoded["message"]["content"]
      assert block["type"] == "image"
      assert Base.decode64!(block["data"]) == png
    end

    test "the model and provider pair of an assistant turn are persisted as strings" do
      entry =
        Entry.assistant_message(
          session_id: "s",
          message: Message.assistant([], model: @haiku, provider: "bedrock")
        )

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert decoded["message"]["provider"] == "bedrock"
      assert decoded["message"]["model"] == @haiku
    end

    test "usage survives on an assistant turn" do
      entry =
        Entry.assistant_message(session_id: "s", message: Message.assistant([], usage: usage()))

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert decoded["message"]["usage"]["input"] == 100
      refute Map.has_key?(decoded["message"]["usage"], "total_tokens")
      refute Map.has_key?(decoded["message"]["usage"], "cost")
    end

    test "a compaction's usage survives" do
      entry =
        Entry.compaction(
          session_id: "s",
          summary: "they discussed it",
          strategy: "summary",
          usage: Pea.Usage.new(input: 5000, output: 100)
        )

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert decoded["strategy"] == "summary"
      assert decoded["usage"]["input"] == 5000
      refute Map.has_key?(decoded, "covers")
    end

    # The reason encode/1 writes every field it persists rather than omitting
    # nils: the key set of a line is then a fact, and a field silently missing
    # from the output is a test failure rather than something a round trip
    # happens not to notice.
    test "a persisted field is written even when it holds nil" do
      encoded = Codec.encode(Entry.error(session_id: "s", error: Pea.Error.new(:transport)))

      assert Map.has_key?(encoded, "phase")
      assert encoded["phase"] == nil
    end
  end

  describe "encode/1 of an error entry" do
    test "carries the fields a reader can act on" do
      error =
        Pea.Error.new(:rate_limited,
          status: 429,
          provider_code: "ThrottlingException",
          message: "slow down",
          request_id: "req-1"
        )

      entry = Entry.error(session_id: "s", error: error, phase: "call_model")

      assert {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode()
      assert decoded["phase"] == "call_model"
      assert decoded["error"]["type"] == "rate_limited"
      assert decoded["error"]["status"] == 429
      assert decoded["error"]["provider_code"] == "ThrottlingException"
      assert decoded["error"]["message"] == "slow down"
      assert decoded["error"]["request_id"] == "req-1"
    end

    test "detail and partial are dropped rather than encoded" do
      error =
        Pea.Error.new(:stream_exception,
          detail: {:some, :untranslatable, self()},
          partial: Message.assistant([Content.text("half")], [])
        )

      encoded = Codec.encode(Entry.error(session_id: "s", error: error))

      refute Map.has_key?(encoded["error"], "detail")
      refute Map.has_key?(encoded["error"], "partial")
    end
  end

  describe "decode/1 round trip" do
    test "every entry kind survives a full JSON round trip unchanged" do
      for {entry, _type} <- one_of_each_kind() do
        assert {:ok, ^entry} =
                 entry |> Codec.encode() |> JSON.encode!() |> JSON.decode!() |> Codec.decode()
      end
    end

    test "a tool result's image survives a round trip" do
      entry =
        tool_result([Content.text("a picture"), Content.image(<<137, 80, 78, 71>>, "image/png")])

      assert round_trip(entry) == entry
    end

    test "seq survives a round trip" do
      entry = Entry.user_message(session_id: "s1", seq: 41, message: Message.user("hi"))

      assert round_trip(entry).seq == 41
    end

    test "a fully populated assistant turn survives, including usage and tags" do
      entry =
        Entry.assistant_message(
          session_id: "s1",
          seq: 1,
          message:
            Message.assistant(
              [
                Content.thinking("weighing it", signature: "sig-xyz"),
                Content.text("here"),
                Content.tool_call("c1", "read", %{"path" => "mix.exs", "limit" => 10})
              ],
              model: @haiku,
              provider: "bedrock",
              usage: usage(),
              stop_reason: :tool_use,
              raw_stop_reason: "tool_use",
              request_id: "resp-1",
              timestamp: ~U[2026-08-09 12:00:00Z]
            )
        )

      assert round_trip(entry) == entry
    end

    test "a timestamp survives as an equal DateTime" do
      at = ~U[2026-08-09 12:34:56.789Z]
      entry = Entry.user_message(session_id: "s1", message: Message.user("hi", timestamp: at))

      assert round_trip(entry).message.timestamp == at
    end

    # The decoder builds messages with struct literals rather than through
    # Pea.Message's constructors, whose timestamp defaults to
    # DateTime.utc_now/0. Decoding through one would stamp persisted history with
    # its read time and write that back on the next append.
    test "a timestampless message stays timestampless rather than being stamped on read" do
      entry =
        Entry.user_message(session_id: "s1", message: Message.user("hi", timestamp: nil))

      assert round_trip(entry).message.timestamp == nil
    end

    test "multi-byte text in a tool result survives" do
      entry = tool_result("☃ said \"hi\"\n")

      assert round_trip(entry) == entry
    end

    test "an image's raw bytes survive" do
      png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>

      entry =
        Entry.user_message(
          session_id: "s1",
          message: Message.user([Content.image(png, "image/png")], timestamp: nil)
        )

      assert [%Content.Image{data: ^png}] = round_trip(entry).message.content
    end

    test "a provider code survives as the string it was" do
      error = Pea.Error.new(:http, status: 500, provider_code: "SomeNewException")
      entry = Entry.error(session_id: "s1", error: error)

      assert round_trip(entry).error.provider_code == "SomeNewException"
    end

    # Stated as its own test because it is the one place a round trip is *not*
    # the identity, and the property below has to exclude it. A silent nil here
    # would otherwise read as a decoder bug forever.
    test "detail and partial come back nil, which is the documented lossy pair" do
      error =
        Pea.Error.new(:stream_exception,
          message: "kept",
          detail: {:some, :untranslatable, self()},
          partial: Message.assistant([Content.text("half")], [])
        )

      decoded = round_trip(Entry.error(session_id: "s1", error: error))

      assert decoded.error.message == "kept"
      assert decoded.error.detail == nil
      assert decoded.error.partial == nil
    end

    test "an entry written without an optional key still reads" do
      encoded = Codec.encode(tool_result("out")) |> Map.drop(["error?"])

      assert {:ok, decoded} = Codec.decode(encoded)
      assert decoded.error? == false
    end
  end

  describe "the pieces" do
    test "an assistant message is written whole, one key per field" do
      message =
        Message.assistant([Content.text("here"), Content.tool_call("c1", "read", %{})],
          model: @haiku,
          provider: "bedrock",
          usage: usage(),
          error: Pea.Error.new(:timeout),
          timestamp: ~U[2026-08-09 12:00:00Z]
        )

      entry = Entry.assistant_message(session_id: "s1", message: message)

      assert Codec.encode(entry)["message"] == %{
               "role" => "assistant",
               "content" => [
                 %{"type" => "text", "text" => "here"},
                 %{"type" => "tool_call", "id" => "c1", "name" => "read", "arguments" => %{}}
               ],
               "model" => @haiku,
               "provider" => "bedrock",
               "usage" => %{
                 "input" => 100,
                 "output" => 20,
                 "cache_read" => 0,
                 "cache_write" => 0,
                 "reasoning" => 0
               },
               "stop_reason" => "pending",
               "raw_stop_reason" => nil,
               "error" => %{
                 "type" => "timeout",
                 "status" => nil,
                 "provider_code" => nil,
                 "message" => nil,
                 "request_id" => nil
               },
               "request_id" => nil,
               "timestamp" => "2026-08-09T12:00:00Z"
             }
    end

    test "an assistant message without usage or error writes nil for both" do
      entry =
        Entry.assistant_message(session_id: "s1", message: Message.assistant([], timestamp: nil))

      encoded = Codec.encode(entry)

      assert encoded["message"]["usage"] == nil
      assert encoded["message"]["error"] == nil
    end

    test "every block type round-trips through a message" do
      blocks = [
        Content.text("hi"),
        Content.thinking("weighing it", signature: "sig"),
        Content.thinking("opaque", redacted?: true),
        Content.tool_call("c1", "read", %{"path" => "mix.exs"}),
        Content.image(<<137, 80, 78, 71>>, "image/png")
      ]

      entry = Entry.user_message(session_id: "s1", message: Message.user(blocks, timestamp: nil))

      assert round_trip(entry).message.content == blocks
    end

    test "a redacted thinking block round-trips its base64 data unchanged" do
      # Stored as the wire sent it, so the bytes behind it never reach JSON.
      redacted = Content.thinking(Base.encode64(<<0, 1, 2, 255>>), redacted?: true)

      entry =
        Entry.assistant_message(
          session_id: "s1",
          message: Message.assistant([redacted], timestamp: nil)
        )

      assert round_trip(entry).message.content == [redacted]
    end

    test "a block that cannot be trusted fails the whole entry, naming the field" do
      assert {:error, %DecodeError{field: "type", value: "wat"}} =
               with_block(%{"type" => "wat"})

      assert {:error, %DecodeError{field: "text"}} = with_block(%{"type" => "text"})

      assert {:error, %DecodeError{field: "data"}} =
               with_block(%{
                 "type" => "image",
                 "data" => "not base64!",
                 "mime_type" => "image/png"
               })
    end
  end

  describe "decode/1 on a log written by an older Pea" do
    # The synthetic fixture retains the legacy usage and cost fields.
    @pre_cost_log "test/fixtures/session_anthropic_tools.jsonl"
    @external_resource @pre_cost_log

    test "a persisted usage carrying cost decodes to its token counts alone" do
      encoded =
        @pre_cost_log
        |> File.stream!()
        |> Enum.find(&(&1 =~ ~s("cost")))
        |> JSON.decode!()

      assert get_in(encoded, ["message", "usage", "cost", "total"]) > 0

      assert {:ok, entry} = Codec.decode(encoded)

      assert entry.message.usage.input == 608
      assert entry.message.usage.output == 172
      refute Map.has_key?(entry.message.usage, :total_tokens)
      refute Map.has_key?(entry.message.usage, :cost)
    end

    # Text blocks used to be written with a `signature` that no provider ever set.
    # Every log written then has `"signature": null` on every text block, and the
    # fixture above is one of them. The key is read past.
    test "a text block persisted with a null signature decodes to a bare text block" do
      block = %{"type" => "text", "text" => "hi", "signature" => nil}

      assert {:ok,
              %Entry.UserMessage{message: %Message.User{content: [%Content.Text{text: "hi"}]}}} =
               with_block(block)
    end

    # Logs written before the field went still carry it.
    test "an interruption written with tasks_stopped still decodes" do
      line = ~s({"type":"interruption","session_id":"s1","seq":1,"tasks_stopped":["t1"]})

      assert {:ok, entry} = line |> JSON.decode!() |> Codec.decode()
      assert entry == Entry.interruption(session_id: "s1", seq: 1)
    end
  end

  describe "decode/1 rejects what it cannot trust" do
    test "a missing seq is refused" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi"))
        |> Codec.encode()
        |> Map.delete("seq")

      assert {:error, %DecodeError{field: "seq", value: nil}} = Codec.decode(encoded)
    end

    test "a seq that is not a non-negative integer is refused" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi")) |> Codec.encode()

      for wrong <- [-1, 1.0, "1", nil] do
        assert {:error, %DecodeError{field: "seq", value: ^wrong}} =
                 encoded |> Map.put("seq", wrong) |> Codec.decode()
      end
    end

    # Every one of these would be a String.to_atom/1 call in a naive decoder,
    # and the atom table is never garbage collected — so a corrupted log would
    # be an unbounded memory leak rather than a decode error.
    test "an unknown entry type names the field rather than failing obscurely" do
      assert {:error, %DecodeError{field: "type", value: "wat"}} =
               Codec.decode(%{"type" => "wat"})
    end

    test "a tool_call entry line is refused" do
      line = %{"type" => "tool_call", "session_id" => "s1", "seq" => 2, "name" => "read"}

      assert {:error, %DecodeError{field: "type", value: "tool_call"}} = Codec.decode(line)
    end

    test "an unknown error type is refused" do
      encoded =
        Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
        |> Codec.encode()
        |> put_in(["error", "type"], "made_up_type")

      assert {:error, %DecodeError{field: "type", value: "made_up_type"}} = Codec.decode(encoded)
    end

    test "an unknown stop reason is refused" do
      encoded =
        Entry.assistant_message(session_id: "s1", message: Message.assistant([], []))
        |> Codec.encode()
        |> put_in(["message", "stop_reason"], "vibes")

      assert {:error, %DecodeError{field: "stop_reason"}} = Codec.decode(encoded)
    end

    test "an entry written with a context_overflow flag reads back as that type" do
      encoded =
        Entry.error(session_id: "s1", error: Pea.Error.new(:http, status: 400))
        |> Codec.encode()
        |> put_in(["error", "provider_code"], "exceed_context_size_error")
        |> put_in(["error", "context_overflow"], true)

      assert {:ok, entry} = Codec.decode(encoded)
      assert entry.error.type == :context_overflow
      assert entry.error.provider_code == "exceed_context_size_error"

      encoded = put_in(encoded, ["error", "context_overflow"], false)

      assert {:ok, entry} = Codec.decode(encoded)
      assert entry.error.type == :http
    end

    test "a provider name from outside this build is read back as written" do
      # The open set, and the reason there is no whitelist to fail: a log written by
      # a Pea carrying a fifth provider is history, not corruption, and a reader
      # that refused it would make an entry log unreadable by the version after the
      # one that wrote it.
      base =
        Codec.encode(
          Entry.assistant_message(session_id: "s1", message: Message.assistant([], []))
        )

      encoded = put_in(base, ["message", "provider"], "openai")

      assert {:ok, decoded} = Codec.decode(encoded)
      assert decoded.message.provider == "openai"
    end

    test "a provider tag that is not a string is refused" do
      # What is left to check once the set is open: the *type*. A number here means
      # the line was written by something other than `encode/1`, and carrying it
      # through would put a non-string where every reader assumes a name.
      base =
        Codec.encode(
          Entry.assistant_message(session_id: "s1", message: Message.assistant([], []))
        )

      assert {:error, %DecodeError{field: "provider"}} =
               Codec.decode(put_in(base, ["message", "provider"], 7))
    end

    test "an unknown content type is refused" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi"))
        |> Codec.encode()
        |> put_in(["message", "content"], [%{"type" => "video"}])

      assert {:error, %DecodeError{field: "type", value: "video"}} = Codec.decode(encoded)
    end

    test "an unknown message role is refused" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi"))
        |> Codec.encode()
        |> put_in(["message", "role"], "system")

      assert {:error, %DecodeError{field: "role", value: "system"}} = Codec.decode(encoded)
    end

    # @enforce_keys checks that struct!/2 was *passed* a key, not that it holds a
    # value, so every one of these decoded to a struct with a nil in it and failed
    # somewhere else entirely: Content.text/2 raising a FunctionClauseError at
    # render time, naming neither the log nor the line. The
    # per-line reporting in Pea.Session.Recorder.read/1 only earns its keep if the
    # line is where the failure happens.
    test "a line missing a field its entry cannot be used without is refused" do
      required = [
        {tool_result("out"), ~w(session_id seq tool_call_id name content)},
        {compaction(), ~w(session_id seq summary strategy)},
        {Entry.error(session_id: "s1", error: Pea.Error.new(:transport)),
         ~w(session_id seq error)},
        {Entry.user_message(session_id: "s1", message: Message.user("hi")), ~w(session_id seq)},
        {assistant(), ~w(session_id seq)}
      ]

      for {entry, fields} <- required, field <- fields do
        encoded = entry |> Codec.encode() |> Map.delete(field)

        # Naming the field is the whole point: "invalid entry" sends the reader to
        # grep a log for the part that is wrong.
        assert {:error, %DecodeError{field: ^field}} = Codec.decode(encoded),
               "#{entry.type} did not refuse a line missing #{field}"
      end
    end

    test "a message entry with no message at all says so" do
      # Reported against "role" rather than "message", and correctly: what the decoder
      # was handed is not a message, and the role is what it dispatches on.
      for entry <- [
            Entry.user_message(session_id: "s1", message: Message.user("hi")),
            Entry.assistant_message(session_id: "s1", message: Message.assistant([], []))
          ] do
        encoded = entry |> Codec.encode() |> Map.delete("message")

        assert {:error, %DecodeError{field: "role", value: nil}} = Codec.decode(encoded)

        encoded = Map.put(encoded, "message", "oops")

        assert {:error, %DecodeError{field: "role", value: "oops"}} = Codec.decode(encoded)
      end
    end

    test "a content block that is not an object is refused with the value itself" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi"))
        |> Codec.encode()
        |> put_in(["message", "content"], ["oops"])

      assert {:error, %DecodeError{field: "type", value: "oops"}} = Codec.decode(encoded)
    end

    test "a tool result's content that is neither blocks nor a string is refused" do
      encoded = tool_result("out") |> Codec.encode() |> Map.put("content", 123)

      assert {:error, %DecodeError{field: "content", value: 123, message: message}} =
               Codec.decode(encoded)

      assert message =~ "not a list of blocks or a string"
    end

    # Both halves of the rule for every optional typed field, in one table so that a
    # field added to one half cannot be missed by the other. Wrong type is refused:
    # `map[field] || default` accepted any type JSON can express, and the crash then
    # landed where it could name neither the log nor the line. For the flags, `!!`
    # read the string "false" as true. Absent still defaults,
    # because absent means "written before this field existed".
    test "an optional typed field is refused when wrong, defaulted when absent" do
      error = Pea.Error.new(:http, status: 500, provider_code: "X", message: "m", request_id: "r")
      error_entry = Entry.error(session_id: "s1", error: error, phase: "call_model")

      assistant =
        assistant(
          model: @haiku,
          provider: "bedrock",
          raw_stop_reason: "end_turn",
          request_id: "r",
          error: error
        )

      fields = [
        {tool_result("out"), ["error?"], 0, false},
        {error_entry, ["phase"], 1, nil},
        {error_entry, ["error", "status"], "500", nil},
        {error_entry, ["error", "provider_code"], 1, nil},
        {error_entry, ["error", "message"], [], nil},
        {error_entry, ["error", "request_id"], 1, nil},
        {assistant, ["message", "model"], 1, nil},
        {assistant, ["message", "provider"], 1, nil},
        {assistant, ["message", "raw_stop_reason"], 1, nil},
        {assistant, ["message", "request_id"], 1, nil},
        {assistant, ["message", "error", "status"], "500", nil}
      ]

      for {entry, path, wrong, default} <- fields do
        encoded = Codec.encode(entry)
        field = List.last(path)
        label = "#{entry.type} #{Enum.join(path, ".")}"

        assert {:error, %DecodeError{field: ^field, value: ^wrong}} =
                 Codec.decode(put_in(encoded, path, wrong)),
               "#{label} accepted #{inspect(wrong)}"

        {_, absent} = pop_in(encoded, path)
        assert {:ok, decoded} = Codec.decode(absent)

        assert get_in(decoded, Enum.map(path, &decoded_key/1)) == default,
               "#{label} did not default when it was absent"
      end
    end

    # Usage counts are arithmetic: they are summed across a transcript and compared
    # against a budget, so a string among them fails in the budget rather than here.
    test "a usage count that is not an integer is refused" do
      encoded =
        Entry.assistant_message(
          session_id: "s1",
          message: Message.assistant([], usage: usage())
        )
        |> Codec.encode()
        |> put_in(["message", "usage", "input"], "100")

      assert {:error, %DecodeError{field: "input"}} = Codec.decode(encoded)
    end

    # A nil text is the quietest of these: it builds a structurally valid Text that
    # Message.text/1 renders as the empty string, because Enum.map_join/2
    # stringifies nil to "". The block stays in the transcript, is counted in the
    # context, and cannot be seen.
    test "a content block missing the string it carries is refused" do
      blocks = [
        {%{"type" => "text"}, "text"},
        {%{"type" => "thinking"}, "thinking"},
        {%{"type" => "tool_call", "name" => "read"}, "id"},
        {%{"type" => "tool_call", "id" => "c1"}, "name"},
        {%{"type" => "image", "data" => Base.encode64("png")}, "mime_type"}
      ]

      for {block, field} <- blocks do
        encoded =
          Entry.user_message(session_id: "s1", message: Message.user("hi"))
          |> Codec.encode()
          |> put_in(["message", "content"], [block])

        assert {:error, %DecodeError{field: ^field}} = Codec.decode(encoded),
               "a #{block["type"]} block was accepted with no #{field}"
      end
    end

    test "a content block's arguments must be a map, as Content.ToolCall's guard says" do
      encoded =
        Entry.assistant_message(
          session_id: "s1",
          message: Message.assistant([Content.tool_call("c1", "read")])
        )
        |> Codec.encode()
        |> put_in(["message", "content", Access.at(0), "arguments"], [{"path", "mix.exs"}])

      assert {:error, %DecodeError{field: "arguments"}} = Codec.decode(encoded)
    end

    # The nested objects need their own refusal, not a guard: a `when is_map(map)`
    # clause with nothing behind it raises FunctionClauseError, which decode/1 does
    # not rescue — it rescues DecodeError only. That escapes Recorder.read/1's
    # per-line reporting entirely and takes the whole file's read down over one bad
    # line, which is worse than the wrong-typed value this describe block is about.
    test "a nested object that is not an object is refused, not raised past decode/1" do
      cases = [
        {compaction(usage: usage()), ["usage"], "usage"},
        {Entry.error(session_id: "s1", error: Pea.Error.new(:transport)), ["error"], "error"},
        {assistant(usage: usage()), ["message", "usage"], "usage"},
        {assistant(error: Pea.Error.new(:timeout)), ["message", "error"], "error"}
      ]

      for {entry, path, field} <- cases do
        encoded = entry |> Codec.encode() |> put_in(path, "not an object")

        assert {:error, %DecodeError{field: ^field}} = Codec.decode(encoded),
               "#{entry.type} raised past decode/1 on a non-object #{Enum.join(path, ".")}"
      end
    end

    test "a malformed timestamp is refused" do
      encoded =
        Entry.user_message(session_id: "s1", message: Message.user("hi"))
        |> Codec.encode()
        |> put_in(["message", "timestamp"], "yesterday")

      assert {:error, %DecodeError{field: "timestamp"}} = Codec.decode(encoded)
    end
  end

  # These are the whitelists that make decoding total, and each is a
  # hand-maintained copy of a union the vocabulary owns. Deriving them would
  # invert the layering; these tests are what catch the drift instead. Each
  # fails by name when a member is added to the union and forgotten here.
  describe "the decode whitelists cover their unions" do
    test "every entry type has a struct to rebuild" do
      tags = Codec.entry_types() |> Map.keys() |> Enum.sort()

      assert tags ==
               Enum.sort(~w(assistant_message compaction error interruption notification
                    tool_result user_message))

      for {_tag, module} <- Codec.entry_types() do
        assert function_exported?(module, :__struct__, 0)
      end
    end

    # The @entry_types comment licenses hand-maintained knowledge of the vocabulary
    # on one condition — that a test catches the drift — and the atom whitelists
    # honour it while the type checks did not. A field whose struct default is a
    # value rather than nil is one whose type a consumer assumes, so this fails by
    # name when a field is added to an entry and read back as `map[field] ||
    # default`. Without it, the type checking is a one-time sweep instead of a rule.
    test "every entry field with a typed default is refused when its type is wrong" do
      checked =
        for {entry, _tag} <- one_of_each_kind(),
            {field, default} <- typed_defaults(entry),
            do: {entry, Atom.to_string(field), default}

      assert checked |> Enum.map(fn {_entry, field, _default} -> field end) |> Enum.sort() ==
               ~w(content error?)

      for {entry, field, default} <- checked do
        wrong = wrong_type_for(default)
        encoded = entry |> Codec.encode() |> Map.put(field, wrong)

        assert {:error, %DecodeError{field: ^field}} = Codec.decode(encoded),
               "#{entry.type} accepted #{field} as #{inspect(wrong)}"
      end
    end

    test "every Pea.Error type decodes" do
      for type <- Codec.error_types() do
        entry = Entry.error(session_id: "s1", error: Pea.Error.new(type))

        assert round_trip(entry).error.type == type
      end
    end

    test "every stop reason decodes" do
      for reason <- Codec.stop_reasons() do
        entry =
          Entry.assistant_message(
            session_id: "s1",
            message: Message.assistant([], stop_reason: reason, timestamp: nil)
          )

        assert round_trip(entry).message.stop_reason == reason
      end
    end
  end

  # The plan's 2.3 check, stated over errors without `detail`/`partial` for the
  # reason the moduledoc gives — that pair is deliberately lossy, so identity
  # cannot hold over it.
  property "decode(encode(entry)) == entry for every entry kind" do
    check all(entry <- entry_generator()) do
      assert {:ok, decoded} =
               entry |> Codec.encode() |> JSON.encode!() |> JSON.decode!() |> Codec.decode()

      assert decoded == entry
    end
  end

  property "an encoded entry is always a single line, so a log stays JSONL" do
    check all(entry <- entry_generator()) do
      refute entry |> Codec.encode() |> JSON.encode!() =~ "\n"
    end
  end

  defp decoded_key(field), do: Access.key!(String.to_existing_atom(field))

  defp round_trip(entry) do
    {:ok, decoded} = entry |> Codec.encode() |> JSON.encode!() |> JSON.decode!() |> Codec.decode()
    decoded
  end

  # Decodes a user-message entry whose content is the one given block.
  defp with_block(block) do
    Entry.user_message(session_id: "s1", message: Message.user("x", timestamp: nil))
    |> Codec.encode()
    |> put_in(["message", "content"], [block])
    |> Codec.decode()
  end

  defp entry_generator do
    gen all(
          entry <-
            StreamData.one_of([
              user_message_generator(),
              assistant_message_generator(),
              tool_result_generator(),
              compaction_generator(),
              error_generator()
            ]),
          seq <- StreamData.non_negative_integer()
        ) do
      %{entry | seq: seq}
    end
  end

  defp user_message_generator do
    gen all(blocks <- StreamData.list_of(content_generator(), max_length: 4), at <- timestamp()) do
      Entry.user_message(session_id: "s1", message: Message.user(blocks, timestamp: at))
    end
  end

  defp assistant_message_generator do
    gen all(
          blocks <- StreamData.list_of(content_generator(), max_length: 4),
          reason <- StreamData.member_of(Codec.stop_reasons()),
          at <- timestamp(),
          with_usage? <- StreamData.boolean()
        ) do
      Entry.assistant_message(
        session_id: "s1",
        message:
          Message.assistant(blocks,
            model: @haiku,
            provider: "bedrock",
            stop_reason: reason,
            usage: if(with_usage?, do: usage()),
            timestamp: at
          )
      )
    end
  end

  defp tool_result_generator do
    gen all(
          content <- StreamData.one_of([StreamData.string(:printable), StreamData.binary()]),
          error? <- StreamData.boolean()
        ) do
      Entry.tool_result(
        session_id: "s1",
        tool_call_id: "c1",
        name: "bash",
        content: content,
        error?: error?
      )
    end
  end

  defp compaction_generator do
    gen all(summary <- StreamData.string(:printable)) do
      Entry.compaction(
        session_id: "s1",
        summary: summary,
        strategy: "summary",
        usage: usage()
      )
    end
  end

  # No `detail` or `partial`: they are the documented lossy pair, covered by
  # their own test above.
  defp error_generator do
    gen all(
          type <- StreamData.member_of(Codec.error_types()),
          code <-
            StreamData.member_of([
              nil,
              "ThrottlingException",
              "invalid_request_error",
              "exceed_context_size_error"
            ]),
          status <- StreamData.one_of([StreamData.constant(nil), StreamData.integer(400..599)]),
          message <- StreamData.one_of([StreamData.constant(nil), StreamData.string(:printable)]),
          phase <- StreamData.member_of([nil, "call_model", "compact", "run_tools"])
        ) do
      Entry.error(
        session_id: "s1",
        error:
          Pea.Error.new(type,
            status: status,
            provider_code: code,
            message: message
          ),
        phase: phase
      )
    end
  end

  defp content_generator do
    StreamData.one_of([
      gen all(text <- StreamData.string(:printable)) do
        Content.text(text)
      end,
      gen all(
            thinking <- StreamData.string(:printable),
            signature <-
              StreamData.one_of([StreamData.constant(nil), StreamData.string(:alphanumeric)])
          ) do
        Content.thinking(thinking, signature: signature)
      end,
      gen all(name <- StreamData.string(:alphanumeric, min_length: 1)) do
        Content.tool_call("c1", name, %{"k" => "v"})
      end,
      gen all(data <- StreamData.binary()) do
        Content.image(data, "image/png")
      end
    ])
  end

  defp timestamp do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.constant(~U[2026-08-09 12:00:00Z]),
      StreamData.constant(~U[2026-08-09 12:34:56.789Z])
    ])
  end

  defp usage do
    Pea.Usage.new(input: 100, output: 20)
  end

  # One of every entry kind, paired with the tag it must carry.
  defp one_of_each_kind do
    [
      {Entry.user_message(session_id: "s1", message: Message.user("hi")), :user_message},
      {assistant(), :assistant_message},
      {tool_result("out"), :tool_result},
      {compaction(), :compaction},
      {Entry.error(session_id: "s1", error: Pea.Error.new(:transport)), :error},
      {Entry.interruption(session_id: "s1"), :interruption},
      {notification(), :notification}
    ]
  end

  defp notification(opts \\ []) do
    Entry.notification(
      Keyword.merge(
        [
          session_id: "s1",
          source: "task:t1",
          content: [Content.text("done"), Content.image(<<137, 80>>, "image/png")],
          timestamp: ~U[2026-09-12 10:00:00Z]
        ],
        opts
      )
    )
  end

  defp compaction(opts \\ []) do
    Entry.compaction(
      Keyword.merge(
        [session_id: "s1", summary: "s", strategy: "summary"],
        opts
      )
    )
  end

  defp assistant(opts \\ []) do
    Entry.assistant_message(session_id: "s1", message: Message.assistant([], opts))
  end

  # A non-nil struct default is the evidence that a consumer assumes the field's
  # type; a nil one says the field is optional and diagnostic. `type` is excluded
  # because it is the dispatch tag, which the entry-type whitelist test owns.
  defp typed_defaults(entry) do
    entry.__struct__
    |> struct()
    |> Map.from_struct()
    |> Map.drop([:type, :seq])
    |> Enum.reject(fn {_field, default} -> is_nil(default) end)
  end

  defp wrong_type_for(default) when is_boolean(default), do: 0
  defp wrong_type_for(default) when is_integer(default), do: "12"
  defp wrong_type_for(default) when is_binary(default), do: ["not a string"]
  defp wrong_type_for(default) when is_list(default), do: "not a list"
  defp wrong_type_for(default) when is_map(default), do: "not a map"

  defp tool_result(content, opts \\ []) do
    Entry.tool_result(
      Keyword.merge(
        [session_id: "s1", tool_call_id: "c1", name: "read", content: content],
        opts
      )
    )
  end
end
