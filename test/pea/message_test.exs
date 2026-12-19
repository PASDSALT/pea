defmodule Pea.MessageTest do
  use ExUnit.Case, async: true

  alias Pea.{Content, Message}

  doctest Pea.Message
  doctest Pea.Content
  doctest Pea.API.Context

  describe "user/2" do
    test "wraps a bare string in a text block and stamps a timestamp" do
      message = Message.user("hello")

      assert message.content == [%Content.Text{text: "hello"}]
      assert %DateTime{} = message.timestamp
    end

    test "accepts explicit content blocks and an explicit timestamp" do
      at = ~U[2026-08-06 12:00:00Z]
      message = Message.user([Content.text("a"), Content.text("b")], timestamp: at)

      assert length(message.content) == 2
      assert message.timestamp == at
    end
  end

  describe "assistant/2" do
    test "defaults to a pending stop reason with no usage yet" do
      message = Message.assistant([], [])

      assert message.stop_reason == :pending
      assert message.usage == nil
      assert message.error == nil
    end

    # No default, unlike Pea.Model where the pair is enforced. An assistant message
    # is also what a caller assembles when replaying history, and there the provider
    # that originally produced it may genuinely not be known — a default would spell
    # that "Bedrock" rather than "unknown".
    test "leaves provider unset rather than guessing at one" do
      message = Message.assistant([], [])

      assert message.provider == nil

      # A name, not a module: what `c:Pea.API.Provider.name/0` returned, which is
      # what the entry log persists.
      tagged = Message.assistant([], provider: "anthropic")
      assert tagged.provider == "anthropic"
    end
  end

  describe "tool_result/4" do
    test "wraps a bare string and defaults to a non-error result" do
      result = Message.tool_result("call_1", "read", "contents")

      assert result.content == [%Content.Text{text: "contents"}]
      refute result.error?
    end

    test "carries the error flag when the tool failed" do
      result = Message.tool_result("call_1", "read", "ENOENT", error?: true)
      assert result.error?
    end
  end

  describe "text/1" do
    test "concatenates text blocks and ignores every other kind" do
      message =
        Message.assistant(
          [
            Content.thinking("reasoning"),
            Content.text("visible "),
            Content.tool_call("c1", "read"),
            Content.text("output")
          ],
          []
        )

      assert Message.text(message) == "visible output"
    end

    test "is empty when there is no text" do
      assert Message.text(Message.assistant([Content.thinking("hmm")], [])) == ""
    end
  end

  describe "tool_calls/1" do
    test "returns tool calls in order" do
      message =
        Message.assistant(
          [Content.tool_call("c1", "read"), Content.text("x"), Content.tool_call("c2", "write")],
          []
        )

      assert Enum.map(Message.tool_calls(message), & &1.id) == ["c1", "c2"]
    end
  end
end
