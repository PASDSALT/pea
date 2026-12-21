defmodule Pea.Session.BridgeTest do
  @moduledoc """
  The log-to-wire chain, end to end: entries appended to a JSONL log, read back,
  put in order, folded, rendered, and built into a Messages request body.

  Every link in that chain has its own tests. This file exists for what those
  cannot assert — that the links *compose*, over entries that went through a file
  rather than being handed straight to the next function. The failure it is
  looking for is a field that survives each step in isolation and is lost between
  two of them, which is exactly what a signed thinking block replayed from disk
  is: `Pea.Session.Codec` has to persist the signature, the fold has to keep the
  block, `render(:continuation)` has to leave it alone, and the wire builder has to
  re-encode it. Any one of those failing produces a 400 on a tool-use turn, and
  nothing before this file looks at more than one of them.

  `Pea.API.Messages.Body.build_body/2` is the builder, because it is the one
  that ships with Pea; a provider package with a wire of its own runs the same
  chain against its builder in its own suite.
  """

  use ExUnit.Case, async: true

  alias Pea.{Content, Message}
  alias Pea.API.{Context, ToolDecl}
  alias Pea.API.Messages.Body
  alias Pea.Session
  alias Pea.Session.{Entry, Recorder}

  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")

  @read_tool ToolDecl.new("read", "Read a file", %{
               "type" => "object",
               "properties" => %{"path" => %{"type" => "string"}},
               "required" => ["path"]
             })

  @moduletag :tmp_dir

  # A real file, not an in-memory list: the point of this file is that the entries
  # have been through the codec and back.
  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(tmp_dir, "session.jsonl")}
  end

  describe "a recorded log renders to a valid Messages body" do
    test "the two-turn conversation arrives in order with its system and tools", %{path: path} do
      body = replay(path, two_turn_log(), @model, &Body.build_body/2)

      assert body["system"] == "Be brief."
      assert [%{"name" => "read"}] = body["tools"]

      assert Enum.map(body["messages"], & &1["role"]) == [
               "user",
               "assistant",
               "user",
               "assistant"
             ]
    end

    # The reason signatures are persisted, and the reason this file exists.
    test "a thinking block replayed from disk keeps its signature", %{path: path} do
      body = replay(path, two_turn_log(), @model, &Body.build_body/2)

      assert [thinking | _] = assistant_content(body, 1)

      assert thinking == %{
               "type" => "thinking",
               "thinking" => "they want the file read",
               "signature" => "sig-xyz"
             }
    end

    # Ids go to the wire as logged. The call and its result must match, which is
    # all the service requires.
    test "the tool call and its result agree on the logged id", %{path: path} do
      body = replay(path, two_turn_log(), @model, &Body.build_body/2)

      assert [_thinking, %{"type" => "tool_use"} = call] = assistant_content(body, 1)
      assert [%{"type" => "tool_result"} = result] = Enum.at(body["messages"], 2)["content"]

      assert call["id"] == result["tool_use_id"]
      assert call["id"] == "call_1"
      assert call["input"] == %{"path" => "mix.exs"}
    end

    test "the tool result carries its whole content to the wire", %{path: path} do
      body = replay(path, two_turn_log(), @model, &Body.build_body/2)

      assert [%{"type" => "tool_result"} = result] = Enum.at(body["messages"], 2)["content"]
      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert text == "defmodule Pea.MixProject do\n" <> String.duplicate("  # padding\n", 40)
    end
  end

  describe "what the fold's decisions look like as a request" do
    # The fold keeps a call whose result never arrived, so a crashed tool run
    # stays diagnosable. That means an unanswered `tool_use` block reaches the
    # wire, which the service accepts — the constraint it enforces is on a
    # result with no call, and the fold has already dropped those.
    test "an unanswered tool call still reaches the wire", %{path: path} do
      log =
        build_log([
          user("run it"),
          assistant([Content.tool_call("call_1", "read", %{"path" => "mix.exs"})])
        ])

      :ok = Recorder.append(path, log)

      body = build(path, @model, &Body.build_body/2)
      assert [%{"type" => "tool_use"}] = assistant_content(body, 1)
    end

    # The compaction replaces the whole log before it, tool turns included, so the
    # body is the summary alone.
    test "a compaction replaces the log before it", %{path: path} do
      log = two_turn_log()
      last = List.last(log)

      compaction =
        Entry.compaction(
          session_id: "s1",
          seq: last.seq + 1,
          summary: "they asked for mix.exs and were shown it",
          strategy: "summary"
        )

      body = replay(path, log ++ [compaction], @model, &Body.build_body/2)

      assert Enum.map(body["messages"], & &1["role"]) == ["user"]

      assert [%{"type" => "text", "text" => summary}] = List.first(body["messages"])["content"]
      assert summary =~ "they asked for mix.exs"

      refute body |> JSON.encode!() |> String.contains?("tool_result")
    end

    test "an error entry is history but not a message", %{path: path} do
      log =
        build_log([
          user("hi"),
          Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
        ])

      body = replay(path, log, @model, &Body.build_body/2)

      assert [%{"role" => "user"}] = body["messages"]
    end
  end

  describe "the summarization target as a request" do
    test "builds a body with no thinking block and no tool blocks", %{path: path} do
      :ok = Recorder.append(path, two_turn_log())
      {:ok, entries} = Recorder.read(path)

      body =
        entries
        |> Session.context(system: "Be brief.")
        |> Session.to_api_context(:summarization)
        |> Body.build_body(@model)

      encoded = JSON.encode!(body)

      refute String.contains?(encoded, ~s("type":"thinking"))
      refute String.contains?(encoded, "tool_use")
      refute String.contains?(encoded, "tool_result")

      # The tool call and its result survive as text, so the summary can mention
      # what was done without inviting the model to continue the loop.
      assert String.contains?(encoded, "[called tool read")
      assert String.contains?(encoded, "[tool read returned]")
    end
  end

  test "to_api_context/2 output is what the API facade takes", %{path: path} do
    :ok = Recorder.append(path, two_turn_log())
    {:ok, entries} = Recorder.read(path)

    context = entries |> Session.context() |> Session.to_api_context()

    assert %Context{} = context
    assert Enum.all?(context.messages, &is_struct(&1))
  end

  # Records a log and builds from it: the whole chain this file is about, in the
  # order it runs.
  defp replay(path, entries, model, build_body) do
    :ok = Recorder.append(path, entries)

    build(path, model, build_body)
  end

  # The reading half on its own, so a test can record first and build later.
  defp build(path, model, build_body) do
    assert {:ok, entries} = Recorder.read(path)
    assert {:ok, ordered} = Session.Log.order(entries)

    ordered
    |> Session.context(system: "Be brief.", tools: [@read_tool])
    |> Session.to_api_context()
    |> build_body.(model)
  end

  # A realistic two-turn conversation: a question, a signed thinking block
  # leading to a tool call, a truncated result, and a final answer.
  defp two_turn_log do
    build_log([
      user("read mix.exs for me"),
      assistant([
        Content.thinking("they want the file read", signature: "sig-xyz"),
        Content.tool_call("call_1", "read", %{"path" => "mix.exs"})
      ]),
      Entry.tool_result(
        session_id: "s1",
        tool_call_id: "call_1",
        name: "read",
        content: "defmodule Pea.MixProject do\n" <> String.duplicate("  # padding\n", 40)
      ),
      assistant([Content.text("It is a mix project.")])
    ])
  end

  # `entries` with each one's seq set to its index.
  defp build_log(entries) do
    entries |> Enum.with_index() |> Enum.map(fn {entry, seq} -> %{entry | seq: seq} end)
  end

  defp user(text), do: Entry.user_message(session_id: "s1", message: Message.user(text))

  defp assistant(content) do
    Entry.assistant_message(
      session_id: "s1",
      message: Message.assistant(content, stop_reason: :stop)
    )
  end

  defp assistant_content(body, index), do: Enum.at(body["messages"], index)["content"]
end
