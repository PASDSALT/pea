defmodule Pea.Core.StateTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Pea.Test.EntryFixtures

  alias Pea.API.ToolDecl
  alias Pea.Content
  alias Pea.Core.State
  alias Pea.Model
  alias Pea.Session.Entry

  doctest Pea.Core.State

  # A model for the tests that are not about one. `State.new/1` requires `:model`, so
  # `new/1` below supplies this unless the test names its own.
  @model Model.new(Pea.API.LocalMessages, "qwen3-8b")

  defp new(opts), do: State.new(Keyword.put_new(opts, :model, @model))

  describe "new/1" do
    test "a session id is required" do
      assert_raise KeyError, fn -> State.new(model: @model) end
    end

    test "a model is required" do
      assert_raise KeyError, fn -> State.new(session_id: "s1") end
    end

    test "anything but a model struct is refused" do
      assert_raise MatchError, fn -> State.new(session_id: "s1", model: "claude-haiku-4-5") end
    end

    # A model built by hand rather than through `Pea.Model.new/3`, so the assertion is
    # about what the state does with the struct it was handed rather than about what
    # the constructor puts on it.
    test "the model a session was given is what every call carries" do
      model = %Model{id: "pea-probe", provider: Pea.API.LocalMessages, opts: [thinking: 2048]}

      state = State.new(session_id: "s1", model: model)

      assert State.model(state) == model
    end
  end

  # The accessor is doctested; what is not is the refusal, and the
  # refusal is the point of checking here rather than at the first `:compact` effect
  # — a session started with the wrong module would otherwise discover it a hundred
  # turns in, at the moment it needed to compact.
  describe "new/1 with a compactor" do
    test "a module implementing the behaviour is taken" do
      state = new(session_id: "s1", compactor: Pea.Compactor.Summary)

      assert State.compactor(state) == Pea.Compactor.Summary
      assert Pea.Compactor.opts(State.compactor(state)) == []
    end

    test "a module paired with options is kept whole, and the module is still the name" do
      state =
        new(
          session_id: "s1",
          compactor: {Pea.Compactor.Summary, context_window: 4096, model: :cheap}
        )

      spec = State.compactor(state)

      assert spec == {Pea.Compactor.Summary, [context_window: 4096, model: :cheap]}
      assert Pea.Compactor.module(spec) == Pea.Compactor.Summary
      assert Pea.Compactor.name(spec) == "summary"
    end

    # The window is the strategy's to read, so it is left in the list untouched rather
    # than lifted out of it.
    test "a paired window stays in the options" do
      state = new(session_id: "s1", compactor: {Pea.Compactor.Summary, context_window: 4096})

      assert Keyword.fetch!(Pea.Compactor.opts(State.compactor(state)), :context_window) == 4096
    end
  end

  describe "should_compact?/2" do
    test "a session without a compactor never compacts" do
      state = new(session_id: "s1", entries: log(3))

      refute State.should_compact?(state, State.context(state))
    end

    test "a history inside the strategy's window is not compacted" do
      state =
        new(
          session_id: "s1",
          entries: log(3),
          compactor: {Pea.Compactor.Summary, context_window: 200_000}
        )

      refute State.should_compact?(state, State.context(state))
    end

    test "a history past the strategy's window is compacted" do
      reply = Pea.Message.assistant([Content.text("ok")], usage: Pea.Usage.new(input: 4_000))
      entry = Entry.assistant_message(session_id: "s1", message: reply)

      state =
        new(
          session_id: "s1",
          entries: [entry],
          compactor: {Pea.Compactor.Summary, context_window: 1_000}
        )

      assert State.should_compact?(state, State.context(state))
    end
  end

  describe "new/1 with entries" do
    test "a log is held in the order it was given" do
      entries = log(3)
      state = new(session_id: "s1", entries: entries)

      assert State.entries(state) == entries
      assert State.leaf(state) == List.last(entries)
      assert State.leaf(state).seq == 2
    end

    test "an empty log has no leaf" do
      state = new(session_id: "s1")

      assert State.entries(state) == []
      assert State.leaf(state) == nil
    end

    test "a list that is not in seq order is rejected" do
      [first, second, third] = log(3)

      assert_raise ArgumentError, ~r/entry 1 has seq 2/, fn ->
        new(session_id: "s1", entries: [first, third, second])
      end
    end

    test "two entries with one seq are not valid" do
      [first, second] = log(2)
      other = user_entry(1, "other")

      assert_raise ArgumentError, ~r/entry 2 has seq 1/, fn ->
        new(session_id: "s1", entries: [first, second, other])
      end
    end

    test "a log that starts after seq 0 is rejected" do
      [_first, second, third] = log(3)

      assert_raise ArgumentError, ~r/entry 0 has seq 1/, fn ->
        new(session_id: "s1", entries: [second, third])
      end
    end
  end

  describe "append/2 and entries/1" do
    test "entries come back in the order they were appended" do
      [first, second] = log(2)

      state =
        new(session_id: "s1")
        |> State.append(first)
        |> State.append(second)

      assert State.entries(state) == [first, second]
      assert State.leaf(state) == second
    end

    # The list is held leaf-first and reversed on the way out, because appending is
    # what a turn does repeatedly and `entries ++ [entry]` is quadratic. This is the
    # property that makes the representation free to change.
    property "order survives any number of appends" do
      check all(count <- integer(0..40)) do
        entries = log(count)
        state = Enum.reduce(entries, new(session_id: "s1"), &State.append(&2, &1))

        assert State.entries(state) == entries
      end
    end
  end

  describe "outstanding_tool_calls/1" do
    test "an empty log has none" do
      assert State.outstanding_tool_calls(new(session_id: "s1")) == []
    end

    test "a call with a result is answered" do
      entries =
        with_seqs([
          asking(["c1"]),
          tool_result_entry(1, "c1", "ls")
        ])

      assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) == []
    end

    test "only the unanswered call of a batch is returned" do
      entries = with_seqs([asking(["c1", "c2"]), tool_result_entry(1, "c1", "ls")])

      assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) ==
               [Content.tool_call("c2", "ls")]
    end

    test "unanswered calls come back in the order they were appended" do
      entries = with_seqs([user_entry(0), asking(["c1"]), asking(["c2", "c3"])])

      assert new(session_id: "s1", entries: entries)
             |> State.outstanding_tool_calls()
             |> Enum.map(& &1.id) == ["c1", "c2", "c3"]
    end

    test "a result that answers no call changes nothing" do
      entries = with_seqs([asking(["c1"]), tool_result_entry(1, "c9", "ls")])

      assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) ==
               [Content.tool_call("c1", "ls")]
    end

    for reason <- [:pending, :max_tokens, :stop, :refusal, :aborted, :error, :context_overflow] do
      test "a #{reason} generation contributes no outstanding calls" do
        entries = with_seqs([asking(["failed"], stop_reason: unquote(reason))])

        assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) == []
      end
    end

    test "mixed histories return only valid unanswered calls in log order" do
      entries =
        with_seqs([
          asking(["first", "answered"]),
          tool_result_entry(1, "answered", "ls"),
          asking(["failed"], stop_reason: :error),
          asking(["overflowed"], stop_reason: :context_overflow),
          asking(["last"])
        ])

      assert new(session_id: "s1", entries: entries)
             |> State.outstanding_tool_calls()
             |> Enum.map(& &1.id) == ["first", "last"]
    end

    test "a later failed generation does not hide an earlier unanswered call" do
      entries =
        with_seqs([
          asking(["first"]),
          asking(["failed"], stop_reason: :error)
        ])

      assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) ==
               [Content.tool_call("first", "ls")]
    end

    test "an aborted message's calls can be cancelled but not executed" do
      entries = with_seqs([asking(["c1"], stop_reason: :aborted)])

      assert State.outstanding_tool_calls(new(session_id: "s1", entries: entries)) == []

      assert State.cancellable_tool_calls(new(session_id: "s1", entries: entries)) ==
               [Content.tool_call("c1", "ls")]
    end
  end

  describe "context/1" do
    test "carries the session, the system prompt and the tools" do
      tool = ToolDecl.new("ls", "List files", %{"type" => "object"})

      context =
        new(session_id: "s1", entries: log(2), system: "Be brief.", tools: [tool])
        |> State.context()

      assert context.session_id == "s1"
      assert context.system == "Be brief."
      assert context.tools == [tool]
      assert Enum.count(context.entries) == 2
    end

    test "an empty log still names its session" do
      assert new(session_id: "s1") |> State.context() |> Map.fetch!(:session_id) == "s1"
    end

    test "reflects what has been appended since" do
      state = new(session_id: "s1")
      assert State.context(state).entries == []

      state = State.append(state, user_entry(0))
      assert Enum.count(State.context(state).entries) == 1
    end
  end

  defp asking(ids, opts \\ [stop_reason: :tool_use]) do
    assistant_entry(0, [content: Enum.map(ids, &Content.tool_call(&1, "ls"))] ++ opts)
  end
end
