defmodule Pea.SessionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Pea.Test.EntryFixtures, only: [with_seqs: 1]

  alias Pea.API.ToolDecl
  alias Pea.Content
  alias Pea.Message
  alias Pea.Session
  alias Pea.Session.Entry

  doctest Pea.Session
  doctest Pea.Session.Context

  describe "context/2 session id" do
    test "is taken from the entries" do
      assert Session.context([user("hi")]).session_id == "s1"
    end

    test "an explicit :session_id wins over the entries'" do
      assert Session.context([user("hi")], session_id: "other").session_id == "other"
    end

    test "raises on an empty list with no :session_id" do
      assert_raise ArgumentError, ~r/needs :session_id when entries is empty/, fn ->
        Session.context([])
      end
    end

    test "an empty list with :session_id is an empty context, not an error" do
      context = Session.context([], session_id: "s1")

      assert context.entries == []
      assert Session.to_api_context(context, :continuation).messages == []
    end

    # Entries carry session_id so a concatenated log can be split back apart.
    # Folding a mixed list would silently produce a conversation that never
    # happened out of two that did.
    test "raises when entries span more than one session" do
      assert_raise ArgumentError, ~r/span more than one session/, fn ->
        Session.context([user("hi"), user("hi", session_id: "s2")])
      end
    end
  end

  describe "context/2 passes through its call-time inputs" do
    test "system and tools ride on the context" do
      tool = ToolDecl.new("read", "Read a file", %{"type" => "object"})
      context = Session.context([user("hi")], system: "be terse", tools: [tool])

      assert context.system == "be terse"
      assert context.tools == [tool]
    end

    test "they default to nil and empty rather than being derived from entries" do
      context = Session.context([user("hi")])

      assert context.system == nil
      assert context.tools == []
    end
  end

  describe "context/2 drops entries that render to nothing" do
    # The fold's output is what reaches the wire. An entry no render target has a
    # message for is history in the log and nothing else, so the compactor and the
    # wire builder never see it.
    test "an error entry" do
      error =
        Entry.error(session_id: "s1", error: Pea.Error.new(:transport), phase: "call_model")

      assert Session.context([user("hi"), error]).entries |> Enum.map(& &1.type) ==
               [:user_message]
    end
  end

  describe "context/2 applies compactions" do
    test "a compaction replaces every entry before it" do
      [old, summary, recent] = with_seqs([user("old news"), compaction(), user("recent")])

      assert Session.context([old, summary, recent]).entries == [summary, recent]
    end

    test "the compaction renders as the first message" do
      entries = with_seqs([user("first"), compaction(), user("second")])

      texts =
        Session.context(entries)
        |> Session.to_api_context(:continuation)
        |> Map.fetch!(:messages)
        |> Enum.map(&Message.text/1)

      assert texts == ["summarised", "second"]
    end

    test "the latest compaction replaces the earlier ones" do
      entries =
        with_seqs([
          user("a"),
          compaction(summary: "first"),
          user("b"),
          compaction(summary: "second"),
          user("c")
        ])

      texts =
        Session.context(entries)
        |> Session.to_api_context(:continuation)
        |> Map.fetch!(:messages)
        |> Enum.map(&Message.text/1)

      assert texts == ["second", "c"]
    end

    test "a compaction at the end leaves only itself" do
      [a, summary] = with_seqs([user("a"), compaction()])

      assert Session.context([a, summary]).entries == [summary]
    end
  end

  describe "context/2 drops orphaned tool results" do
    test "a result whose call was compacted away is dropped" do
      [assistant, result] = answered_call()
      entries = with_seqs([assistant, compaction(), result])

      types = Session.context(entries).entries |> Enum.map(& &1.type)

      assert types == [:compaction]
    end

    test "a result whose call is present is kept" do
      entries = answered_call()

      types = Session.context(entries).entries |> Enum.map(& &1.type)

      assert types == [:assistant_message, :tool_result]
    end

    test "only the orphan is dropped when one of two results is answerable" do
      [assistant, answered] = answered_call()
      orphan = tool_result("gone")

      kept = Session.context([assistant, answered, orphan]).entries

      assert Enum.map(kept, & &1.type) == [:assistant_message, :tool_result]
      assert Enum.at(kept, 1).tool_call_id == "c1"
    end
  end

  describe "context/2 drops a failed generation's message" do
    # The pair a mid-stream failure records, and why the message goes: nothing
    # renders the error entry, so a kept partial would show the model half a
    # sentence with nothing saying it was cut off — and, as the final message of a
    # retry, a 400 on both providers if it ends in whitespace, which a stream dying
    # between tokens usually does. Both go.
    test "the partial and its error entry both go" do
      entries = [
        user("hi"),
        assistant([Content.text("The answer is ")], stop_reason: :error),
        Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
      ]

      assert Session.context(entries).entries |> Enum.map(& &1.type) == [:user_message]

      assert Session.context(entries)
             |> Session.to_api_context(:continuation)
             |> Map.fetch!(:messages)
             |> Enum.map(&Message.text/1) == [
               "hi"
             ]
    end

    test "a generation that asked for tools and named none goes too" do
      entries = [user("hi"), assistant([Content.text("here goes")], stop_reason: :tool_use)]

      assert Session.context(entries).entries |> Enum.map(& &1.type) == [:user_message]
    end

    # The other five stop reasons are turns that ended for a reason the log
    # records, not failures. `:pending` is the struct default, so dropping it would
    # silently discard every prefill a caller hand-assembled.
    for reason <- [:pending, :stop, :max_tokens, :refusal, :aborted] do
      test "a turn that ended with #{inspect(reason)} is kept" do
        entries = [
          user("hi"),
          assistant([Content.text("said something")], stop_reason: unquote(reason))
        ]

        assert Session.context(entries).entries |> Enum.map(& &1.type) ==
                 [:user_message, :assistant_message]
      end
    end

    test "a tool call the partial did get out is kept, and its result is orphaned" do
      entries = [
        assistant([Content.tool_call("c1", "read")], stop_reason: :error),
        tool_result("c1")
      ]

      assert Session.context(entries).entries == []
    end
  end

  describe "render/2 :continuation" do
    test "user and assistant messages pass through as stored" do
      message = Message.assistant([Content.text("hello")], stop_reason: :stop)
      entries = [user("hi"), Entry.assistant_message(session_id: "s1", message: message)]

      assert [%Message.User{}, %Message.Assistant{} = rendered] =
               Session.context(entries)
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)

      assert rendered == message
    end

    # The reason 2.1 stores signatures at all: replaying a turn where a tool call
    # followed thinking requires the signature back verbatim.
    test "a thinking block keeps its signature" do
      message =
        Message.assistant(
          [Content.thinking("weighing", signature: "sig-abc"), Content.tool_call("c1", "read")],
          []
        )

      assert [rendered] =
               [Entry.assistant_message(session_id: "s1", message: message)]
               |> Session.context()
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)

      assert [%Content.Thinking{signature: "sig-abc"}, %Content.ToolCall{}] = rendered.content
    end

    test "a tool result renders as a ToolResult message naming its call" do
      entries = answered_call()

      assert [_assistant, %Message.ToolResult{} = rendered] =
               Session.context(entries)
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)

      assert rendered.tool_call_id == "c1"
      assert rendered.tool_name == "read"
      assert Message.text(rendered) == "file contents"
    end

    for error? <- [false, true] do
      test "an empty tool result with error?: #{error?} still answers its call" do
        error? = unquote(error?)

        entries =
          with_seqs([
            assistant([Content.tool_call("c1", "read")], stop_reason: :tool_use),
            tool_result("c1", content: [], error?: error?)
          ])

        context = Session.context(entries)
        assert context.entries == entries

        assert [%Message.Assistant{}, %Message.ToolResult{} = result] =
                 Session.to_api_context(context, :continuation).messages

        assert result.tool_call_id == "c1"
        assert result.tool_name == "read"
        assert result.error? == error?
        assert result.content == []
        assert result == Entry.message(List.last(entries))
      end
    end

    test "a batch preserves empty and nonempty results in order" do
      calls = for id <- ["c1", "c2", "c3"], do: Content.tool_call(id, "read")

      entries =
        with_seqs([
          assistant(calls, stop_reason: :tool_use),
          tool_result("c1", content: []),
          tool_result("c2", content: "contents"),
          tool_result("c3", content: [], error?: true)
        ])

      assert [_assistant | results] =
               entries |> Session.context() |> Session.to_api_context() |> Map.fetch!(:messages)

      assert results == Enum.map(tl(entries), &Entry.message/1)
    end

    test "error entries render to nothing" do
      entries = [
        user("hi"),
        Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
      ]

      assert [%Message.User{}] =
               Session.context(entries)
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)
    end

    test "a compaction renders as a user message carrying the summary" do
      old = user("old")

      assert [rendered] =
               Session.context(with_seqs([old, compaction()]))
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)

      assert %Message.User{} = rendered
      assert Message.text(rendered) == "summarised"
    end

    # Both targets, in one test, because the clause takes no target: an interruption
    # says the same thing to a model continuing the conversation and to one
    # summarising it, and a target-specific version would be the surprise.
    test "an interruption renders as a bracketed user message under either target" do
      entries = [user("count the lines in mix.exs"), Entry.interruption(session_id: "s1")]

      for target <- [:continuation, :summarization] do
        assert [%Message.User{}, %Message.User{} = rendered] =
                 Session.context(entries)
                 |> Session.to_api_context(target)
                 |> Map.fetch!(:messages)

        assert Message.text(rendered) == "[the user interrupted the turn]"
        assert rendered.timestamp == nil
      end
    end

    test "a notification renders as a user message opening with its source" do
      notification =
        Entry.notification(
          session_id: "s1",
          source: "task:t1",
          content: [Content.text("exited 0"), Content.image(<<137, 80>>, "image/png")]
        )

      entries = [user("run the build"), notification]

      for target <- [:continuation, :summarization] do
        assert [%Message.User{}, %Message.User{} = rendered] =
                 Session.context(entries)
                 |> Session.to_api_context(target)
                 |> Map.fetch!(:messages)

        assert [
                 %Content.Text{text: "[notification from task:t1]"},
                 %Content.Text{text: "exited 0"},
                 %Content.Image{}
               ] = rendered.content

        assert rendered.timestamp == nil
      end
    end
  end

  describe "to_api_context/2" do
    test "carries the system prompt, the rendered messages and the tools" do
      tool = ToolDecl.new("read", "Read a file", %{"type" => "object"})

      context =
        [user("hi")]
        |> Session.context(system: "Be brief.", tools: [tool])
        |> Session.to_api_context()

      assert context.system == "Be brief."
      assert context.tools == [tool]
      assert Enum.map(context.messages, &Message.text/1) == ["hi"]
    end

    test "renders for :continuation by default" do
      context =
        Session.context([
          assistant([Content.thinking("weighing", signature: "s"), Content.text("hi")])
        ])

      assert [rendered] = Session.to_api_context(context).messages
      assert Enum.map(rendered.content, & &1.type) == [:thinking, :text]
    end

    test "renders for the target it is given" do
      context =
        Session.context([assistant([Content.thinking("weighing"), Content.text("hi")])])

      assert [rendered] = Session.to_api_context(context, :summarization).messages
      assert Enum.map(rendered.content, & &1.type) == [:text]
    end

    # A context is the inputs to one request, and the session an entry came from
    # is not one of them. Asserted rather than left implicit because the field is
    # right there on the context and dropping it is the decision.
    test "does not carry the session id" do
      context = Session.context([user("hi")]) |> Session.to_api_context()

      refute Map.has_key?(context, :session_id)
    end

    test "an empty context produces an API context with no messages" do
      context = Session.context([], session_id: "s1") |> Session.to_api_context()

      assert context.messages == []
      assert context.system == nil
    end
  end

  describe "render/2 :summarization" do
    test "an empty tool result retains its summary marker" do
      entries =
        with_seqs([
          assistant([Content.tool_call("c1", "read")], stop_reason: :tool_use),
          tool_result("c1", content: [])
        ])

      assert [_assistant, %Message.User{} = result] =
               entries
               |> Session.context()
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert Message.text(result) == "[tool read returned]"
    end

    test "thinking blocks are dropped and text is kept" do
      message =
        Message.assistant([Content.thinking("privately"), Content.text("publicly")], [])

      assert [rendered] =
               [Entry.assistant_message(session_id: "s1", message: message)]
               |> Session.context()
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert Enum.map(rendered.content, & &1.type) == [:text]
      assert Message.text(rendered) == "publicly"
    end

    test "a tool call becomes text naming the tool and its arguments" do
      message = Message.assistant([Content.tool_call("c1", "read", %{"path" => "a.ex"})], [])

      assert [rendered] =
               [Entry.assistant_message(session_id: "s1", message: message)]
               |> Session.context()
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert Enum.map(rendered.content, & &1.type) == [:text]
      assert Message.text(rendered) == ~s([called tool read with {"path":"a.ex"}])
    end

    # A ToolResult message with no matching tool_use block is a 400, and a
    # summarizing call is not replaying the turn that made the call.
    test "a tool result becomes a user message, not a ToolResult message" do
      entries = answered_call()

      assert [_assistant, rendered] =
               Session.context(entries)
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert %Message.User{} = rendered
      assert Message.text(rendered) == "[tool read returned]file contents"
    end

    test "a long tool result keeps its first 2,000 characters and says how many went" do
      [assistant, result] = answered_call()
      result = %{result | content: [Content.text(String.duplicate("a", 2_500))]}

      assert [_assistant, rendered] =
               Session.context([assistant, %{result | seq: 1}])
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert [_header, %Content.Text{text: text}] = rendered.content
      assert text == String.duplicate("a", 2_000) <> "[... 500 more characters]"
    end

    test "a tool result's image becomes a placeholder" do
      [assistant, result] = answered_call()
      result = %{result | content: [Content.image("aGk=", "image/png")]}

      assert [_assistant, rendered] =
               Session.context([assistant, %{result | seq: 1}])
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)

      assert Message.text(rendered) == "[tool read returned][image]"
    end

    test "the continuation target sends the tool result whole" do
      [assistant, result] = answered_call()
      long = String.duplicate("a", 2_500)
      result = %{result | content: [Content.text(long)]}

      assert [_assistant, rendered] =
               Session.context([assistant, %{result | seq: 1}])
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)

      assert Message.text(rendered) == long
    end

    test "no message of either target carries a thinking block or a tool call" do
      entries = answered_call()

      tags =
        Session.context(entries)
        |> Session.to_api_context(:summarization)
        |> Map.fetch!(:messages)
        |> Enum.flat_map(& &1.content)
        |> Enum.map(& &1.type)
        |> Enum.uniq()

      assert tags == [:text]
    end
  end

  describe "render/2 drops empty messages" do
    test "empty ordinary user and assistant messages are omitted under both targets" do
      entries = with_seqs([user([]), assistant([], stop_reason: :stop), user("kept")])

      for target <- [:continuation, :summarization] do
        assert [%Message.User{} = kept] =
                 entries
                 |> Session.context()
                 |> Session.to_api_context(target)
                 |> Map.fetch!(:messages)

        assert Message.text(kept) == "kept"
      end
    end

    # An assistant turn that was nothing but reasoning renders to a message with
    # no content under :summarization. Keeping it would not fail — both wire
    # builders substitute `<empty>` for an empty content list — which is the
    # problem: the model would be sent a turn whose whole content is "<empty>".
    test "a thinking-only assistant turn disappears under :summarization" do
      message = Message.assistant([Content.thinking("only reasoning")], [])
      entries = [user("hi"), Entry.assistant_message(session_id: "s1", message: message)]

      assert [%Message.User{}] =
               Session.context(entries)
               |> Session.to_api_context(:summarization)
               |> Map.fetch!(:messages)
    end

    test "the same turn survives under :continuation, where the block is valid" do
      message = Message.assistant([Content.thinking("only reasoning")], [])
      entries = [user("hi"), Entry.assistant_message(session_id: "s1", message: message)]

      assert [_user, _assistant] =
               Session.context(entries)
               |> Session.to_api_context(:continuation)
               |> Map.fetch!(:messages)
    end
  end

  describe "purity" do
    test "context/2 and render/2 are deterministic" do
      entries = answered_call()
      entries = [user("hi") | entries]

      assert Session.context(entries) == Session.context(entries)

      for target <- [:continuation, :summarization] do
        rendered =
          Session.context(entries) |> Session.to_api_context(target) |> Map.fetch!(:messages)

        assert rendered ==
                 Session.context(entries)
                 |> Session.to_api_context(target)
                 |> Map.fetch!(:messages)
      end
    end

    # Synthesized messages would otherwise be stamped with the current time,
    # which makes a render unequal to itself and 3.3's replay untestable.
    test "synthesized messages carry no timestamp" do
      old = user("old")
      [assistant, result] = answered_call()
      entries = with_seqs([old, compaction(), assistant, result])

      synthesized =
        Session.context(entries)
        |> Session.to_api_context(:summarization)
        |> Map.fetch!(:messages)
        |> Enum.filter(&is_struct(&1, Message.User))

      assert length(synthesized) == 2
      assert Enum.all?(synthesized, &(&1.timestamp == nil))
    end
  end

  describe "properties" do
    property "no tool-result message is ever rendered without its call" do
      check all(entries <- log()) do
        context = Session.context(entries, session_id: "s1")

        for target <- [:continuation, :summarization] do
          messages = Session.to_api_context(context, target).messages

          offered =
            messages
            |> Enum.filter(&is_struct(&1, Message.Assistant))
            |> Enum.flat_map(&Message.tool_calls/1)
            |> MapSet.new(& &1.id)

          answered =
            messages
            |> Enum.filter(&is_struct(&1, Message.ToolResult))
            |> MapSet.new(& &1.tool_call_id)

          assert MapSet.subset?(answered, offered),
                 "orphaned tool results #{inspect(MapSet.difference(answered, offered))}"
        end
      end
    end

    property "the fold is idempotent: folding a context's entries changes nothing" do
      check all(entries <- log()) do
        once = Session.context(entries, session_id: "s1")
        twice = Session.context(once.entries, session_id: "s1")

        assert once == twice
      end
    end

    # No separate "render is idempotent under re-folding" property: the one above
    # asserts the two contexts are equal, and render/2 is a pure function of a
    # context, so rendering them equally is a corollary rather than a check.
    # Render purity itself is the "deterministic" test above.
    property "the surviving set is always a subsequence of the input" do
      check all(entries <- log()) do
        kept = Session.context(entries, session_id: "s1").entries
        kept_seqs = MapSet.new(kept, & &1.seq)

        assert kept == Enum.filter(entries, &MapSet.member?(kept_seqs, &1.seq))
      end
    end

    property "no rendered message has empty content" do
      check all(entries <- log()) do
        context = Session.context(entries, session_id: "s1")

        for target <- [:continuation, :summarization],
            message <- Session.to_api_context(context, target).messages do
          refute message.content == []
        end
      end
    end
  end

  # Every log shape the fold has a rule about.
  @shapes [
    :user,
    :assistant,
    :assistant_with_call,
    :answered_call,
    :orphan_result,
    :error,
    :failed_generation,
    :failed_call,
    :compaction
  ]

  # A log built from those shapes, appended in order and numbered as it goes.
  # Accumulated in reverse and reversed once, so a step can see what it follows
  # without appending to a tail. The step index names ids, rather than the
  # accumulator's length.
  defp log do
    gen all(shapes <- list_of(member_of(@shapes), max_length: 12)) do
      shapes
      |> Enum.with_index()
      |> Enum.reduce([], fn {shape, index}, acc ->
        shape
        |> entries_for(index, acc)
        |> Enum.with_index(length(acc))
        |> Enum.map(fn {entry, seq} -> %{entry | seq: seq} end)
        |> Enum.reverse()
        |> Kernel.++(acc)
      end)
      |> Enum.reverse()
    end
  end

  defp entries_for(:user, index, _acc), do: [user("u#{index}")]
  defp entries_for(:assistant, index, _acc), do: [assistant([Content.text("a#{index}")])]

  defp entries_for(:assistant_with_call, index, _acc) do
    [assistant([Content.text("using a tool"), Content.tool_call("call_#{index}", "read")])]
  end

  defp entries_for(:answered_call, index, _acc) do
    id = "call_#{index}"

    [assistant([Content.tool_call(id, "read")]), tool_result(id)]
  end

  defp entries_for(:orphan_result, index, _acc), do: [tool_result("missing_#{index}")]

  defp entries_for(:error, _index, _acc) do
    [Entry.error(session_id: "s1", error: Pea.Error.new(:transport))]
  end

  # What a stream that died mid-token leaves: the partial as it arrived, ending in
  # the space that used to make the retry a 400, and the error entry beside it.
  defp entries_for(:failed_generation, index, _acc) do
    [
      assistant([Content.text("half an ans #{index} ")], stop_reason: :error),
      Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
    ]
  end

  # The cascade: a partial that got a whole tool_use block out before dying, and a
  # result answering it. Dropping the message has to orphan the result, which only
  # holds if the two rules run in that order.
  defp entries_for(:failed_call, index, _acc) do
    id = "failed_#{index}"

    [
      assistant([Content.tool_call(id, "read")], stop_reason: :error),
      Entry.error(session_id: "s1", error: Pea.Error.new(:transport)),
      tool_result(id)
    ]
  end

  defp entries_for(:compaction, index, _acc), do: [compaction(summary: "summarised #{index}")]

  defp user(text, opts \\ []) do
    Entry.user_message(
      session_id: Keyword.get(opts, :session_id, "s1"),
      seq: Keyword.get(opts, :seq, 0),
      message: Message.user(text)
    )
  end

  defp assistant(content, opts \\ []) do
    Entry.assistant_message(session_id: "s1", message: Message.assistant(content, opts))
  end

  defp tool_result(call_id, opts \\ []) do
    Entry.tool_result(
      Keyword.merge(
        [session_id: "s1", tool_call_id: call_id, name: "read", content: "file contents"],
        opts
      )
    )
  end

  defp compaction(opts \\ []) do
    Entry.compaction(
      Keyword.merge([session_id: "s1", summary: "summarised", strategy: "summary"], opts)
    )
  end

  # An assistant turn that called a tool, and the result answering it.
  defp answered_call, do: [assistant([Content.tool_call("c1", "read")]), tool_result("c1")]
end
