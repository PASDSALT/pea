defmodule Pea.Session.EntryTest do
  use ExUnit.Case, async: true

  alias Pea.Content
  alias Pea.Message
  alias Pea.Session.Entry

  doctest Pea.Session.Entry

  describe "construction" do
    test "every kind defaults seq to 0" do
      for {entry, _type} <- one_of_each_kind() do
        assert entry.session_id == "s1"
        assert entry.seq == 0
      end
    end

    test "the type tag is per struct and matches the module" do
      for {entry, type} <- one_of_each_kind() do
        assert entry.type == type
      end
    end

    # The tag is what a decoder dispatches on, so a caller able to set it could
    # write an entry that reads back as a different kind than it is.
    test "a caller cannot override the type tag" do
      entry =
        Entry.user_message(
          session_id: "s1",
          message: Message.user("hi"),
          type: :assistant_message
        )

      assert entry.type == :user_message
    end

    test "a caller may supply a seq" do
      entry = Entry.user_message(session_id: "s1", message: Message.user("hi"), seq: 3)

      assert entry.seq == 3
    end

    test "a supplied seq must be a non-negative integer" do
      for seq <- [nil, -1, 1.0, "1"] do
        assert_raise ArgumentError, ~r/:seq must be a non-negative integer/, fn ->
          Entry.user_message(session_id: "s1", message: Message.user("hi"), seq: seq)
        end
      end
    end

    test "@enforce_keys rejects an entry with no session" do
      assert_raise ArgumentError, fn ->
        Entry.user_message(message: Message.user("hi"))
      end
    end
  end

  describe "tool_result/1" do
    test "content is stored whole" do
      content = String.duplicate("a", 100_000)

      assert tool_result(content).content == [Pea.Content.text(content)]
    end

    # A NUL is valid UTF-8 and still unstorable: JSON writes it as the escape for
    # U+0000 and Postgres refuses that inside a jsonb string.
    test "bytes that are not valid UTF-8, and NUL bytes, become the replacement character" do
      entry = tool_result(<<"a", 0x80, "b", 0, "c">>)

      assert entry.content == [Pea.Content.text("a\uFFFDb\uFFFDc")]
      assert [%Pea.Content.Text{text: text}] = entry.content
      assert String.valid?(text)
      assert JSON.encode!(text)
    end

    test "text blocks are replaced and an image is kept as it is" do
      image = Pea.Content.image(<<137, 80, 0, 255>>, "image/png")

      assert tool_result([Pea.Content.text(<<"a", 0>>), image]).content == [
               Pea.Content.text("a\uFFFD"),
               image
             ]
    end

    test "an incomplete sequence at the end is replaced, not dropped" do
      assert tool_result(<<"a", 0xE6, 0x97>>).content == [Pea.Content.text("a\uFFFD")]
    end

    test "the error flag rides on the entry, not on the text" do
      assert tool_result("boom", error?: true).error?
      refute tool_result("fine").error?
    end
  end

  describe "message/1" do
    test "message entries return the message they wrap" do
      user = Message.user("hi")
      assistant = Message.assistant([Content.text("hello")], stop_reason: :stop)

      assert Entry.user_message(session_id: "s", message: user) |> Entry.message() == user

      assert Entry.assistant_message(session_id: "s", message: assistant) |> Entry.message() ==
               assistant
    end

    test "a tool result becomes a ToolResult message carrying its stored content" do
      message = tool_result("the output", error?: true) |> Entry.message()

      assert %Message.ToolResult{} = message
      assert message.tool_call_id == "c1"
      assert message.tool_name == "read"
      assert message.error?
      assert Message.text(message) == "the output"
    end

    # The message is built rather than stored, and Message.tool_result/4 defaults
    # its timestamp to DateTime.utc_now/0. Taking that default made two renders of
    # one context unequal — found by 2.2's idempotence property, pinned here
    # because this is the function that has to stay pure.
    test "a built tool-result message is timestampless, so the same entry maps to the same message" do
      entry = tool_result("out")

      assert Entry.message(entry).timestamp == nil
      assert Entry.message(entry) == Entry.message(entry)
    end

    test "the kinds that contribute no message say so, rather than the fold guessing" do
      assert Entry.compaction(session_id: "s", summary: "x", strategy: "k")
             |> Entry.message() == nil

      assert Entry.error(session_id: "s", error: Pea.Error.new(:crash))
             |> Entry.message() == nil

      assert Entry.interruption(session_id: "s") |> Entry.message() == nil
    end
  end

  describe "interruption/1" do
    test "records its position" do
      entry = Entry.interruption(session_id: "s1", seq: 1)

      assert entry.type == :interruption
      assert entry.seq == 1
      assert entry |> Map.keys() |> Enum.sort() == [:__struct__, :seq, :session_id, :type]
    end
  end

  describe "compaction/1" do
    test "requires a summary" do
      assert_raise ArgumentError, fn ->
        Entry.compaction(session_id: "s1", strategy: "summary")
      end
    end

    test "records both what it cost and what it was reducing" do
      usage = Pea.Usage.new(input: 5000, output: 100)

      entry =
        Entry.compaction(
          session_id: "s1",
          summary: "s",
          strategy: "summary",
          usage: usage
        )

      assert entry.usage == usage
    end
  end

  # One of every entry kind, paired with the tag it must carry. Shared by the two
  # tests that need all of them: id minting and tag correctness. Every entry uses
  # session_id "s1", which those tests assert.
  #
  # Pea.Session.CodecTest has its own copy, which is not an oversight: it asserts
  # the same kinds against the *log format*, and a shared fixture would let a change
  # made for one file's benefit quietly weaken the other's coverage.
  defp one_of_each_kind do
    [
      {Entry.user_message(session_id: "s1", message: Message.user("hi")), :user_message},
      {Entry.assistant_message(session_id: "s1", message: Message.assistant([], [])),
       :assistant_message},
      {tool_result("out"), :tool_result},
      {Entry.compaction(session_id: "s1", summary: "s", strategy: "summary"), :compaction},
      {Entry.error(session_id: "s1", error: Pea.Error.new(:transport)), :error},
      {Entry.interruption(session_id: "s1"), :interruption}
    ]
  end

  defp tool_result(content, opts \\ []) do
    Entry.tool_result(
      Keyword.merge(
        [session_id: "s1", tool_call_id: "c1", name: "read", content: content],
        opts
      )
    )
  end
end
