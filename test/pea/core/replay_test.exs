defmodule Pea.Core.ReplayTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Pea.Test.EntryFixtures

  alias Pea.Compactor.Summary
  alias Pea.Core.State
  alias Pea.Session.{Entry, Recorder}
  alias Pea.Test.Replay
  alias Pea.{Content, Core, Error, Message, Session}

  doctest Pea.Test.Replay

  @moduletag :tmp_dir

  # Every stop reason that ends a turn without anything having gone wrong. The same
  # list `Pea.CoreTest` calls `@quiet_halts`, and the reason it is worth repeating
  # here is the property below: these are exactly the halts that stay halted.
  @quiet_halts [:stop, :max_tokens, :refusal, :aborted]

  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(tmp_dir, "session.jsonl")}
  end

  describe "inputs/1" do
    test "a tool turn is a user message, two model results, and one batch" do
      assert Replay.inputs(tool_turn()) |> Enum.map(&elem(&1, 0)) ==
               [:user_message, :model_result, :tool_results, :model_result]
    end

    # A log cannot say whether a batch came back at once or in pieces — the entries
    # are adjacent either way. One batch is the reading that matches what
    # Pea.Tool.Runner does, and the consequence of it being the wrong one is a
    # trace with an extra {:run_tools, _} in it rather than a different log. See the
    # "blind spot" describe below, which is where that is pinned.
    test "a run of tool results is one batch" do
      assert [_user, _model, {:tool_results, results}, _final] = Replay.inputs(tool_turn())
      assert Enum.map(results, & &1.tool_call_id) == ["c1", "c2"]
    end

    test "an error entry after a failed generation is that generation's consequence" do
      entries = [
        user_entry(0, "hi"),
        assistant_entry(1, stop_reason: :error, content: [Content.text("half")]),
        error_entry(2)
      ]

      assert Replay.inputs(entries) |> Enum.map(&elem(&1, 0)) == [:user_message, :model_result]
    end

    # An overflow's error entry and a failed generation's are the same entry with
    # the same phase, and only the first is an input. What tells them apart is what
    # precedes them, so an error entry that follows a *successful* generation
    # belongs to neither story and is refused rather than guessed at.
    test "an error entry that explains nothing is refused" do
      entries = [
        user_entry(0, "hi"),
        assistant_entry(1, stop_reason: :stop),
        error_entry(2)
      ]

      assert_raise ArgumentError, ~r/cannot tell what produced the error entry at seq 2/, fn ->
        Replay.inputs(entries)
      end
    end

    test "an error entry at the root of a log is refused too" do
      assert_raise ArgumentError, ~r/at seq 0/, fn -> Replay.inputs([error_entry(0)]) end
    end

    # The refusal `walk/2`'s totality would otherwise make a FunctionClauseError. An
    # interrupted turn's entries are the giveaway: the assistant message above the
    # marker reads exactly like a generation that ended on its own, so inverting the
    # log would hand the core a `:model_result` and the trace would show the turn
    # carrying on from a partial answer the user stopped.
    test "an interruption cannot be replayed" do
      entries = [
        user_entry(0, "hi"),
        assistant_entry(1, stop_reason: :aborted),
        Entry.interruption(session_id: "s1", seq: 2)
      ]

      assert_raise ArgumentError, ~r/the interruption at seq 2 cannot be replayed/, fn ->
        Replay.inputs(entries)
      end
    end

    # The summary and the usage are the entry's own, and the log replays like any
    # other. The overflowed generation in the middle is the log a refused history
    # leaves.
    test "a compaction is an input, rebuilt from the entry it became" do
      log =
        with_seqs([
          user_entry(0, "hi"),
          overflowed_entry(1),
          compaction_entry(2, "they said hello")
        ])

      assert [
               {:user_message, _},
               {:model_result, message},
               {:compaction, {:ok, "they said hello", nil}}
             ] = Replay.inputs(log)

      assert message.stop_reason == :context_overflow

      assert {effects, state} = Replay.run(log, compactor: Summary)
      assert Enum.map(State.entries(state), & &1.seq) == [0, 1, 2]

      # The field the core stamps for itself, which is the one a replay does not take
      # from the log: the strategy is the module this replay was given. So the entries
      # either side of it match and this one says who replayed it.
      replayed = List.last(State.entries(state))

      assert %Entry.Compaction{summary: "they said hello"} = replayed
      assert replayed.strategy == "summary"

      # The overflowed generation recorded and the history handed to the strategy, then
      # the summary recorded and the call remade against the shorter history.
      assert trace(effects) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:compact, [0]},
               {:emit, [2]},
               {:call_model, [:user]}
             ]
    end

    # A compaction that failed is an input too, and the one error entry that stands
    # on its own: the strategy's error is the whole of what came back, and the phase is
    # what says this entry is that and not a generation's consequence.
    test "a failed compaction is an input, read from its error entry" do
      error = Error.new(:compactor, message: "could not write /nowhere")

      log = [
        user_entry(0, "hi"),
        overflowed_entry(1),
        error_entry(2, error, "compact")
      ]

      assert [
               {:user_message, _},
               {:model_result, message},
               {:compaction, {:error, ^error}}
             ] = Replay.inputs(log)

      assert message.stop_reason == :context_overflow

      assert {effects, state} = Replay.run(log, compactor: Summary)
      assert Enum.map(State.entries(state), & &1.seq) == [0, 1, 2]
      assert %Entry.Error{phase: "compact", error: ^error} = List.last(State.entries(state))

      assert trace(effects) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:compact, [0]},
               {:emit, [2]},
               {:halt, {:error, error}}
             ]
    end
  end

  describe "replaying a recorded log" do
    # The checkpoint. A whole tool-using turn goes to disk through the Recorder,
    # comes back through read/1 and Pea.Session.Log.order/1, and the effects it replays to
    # are asserted as a literal list — the entries each step emits, the conversation
    # each model call is made with, the tool ids run, and the halt.
    test "the effect trace is what the log says happened", %{path: path} do
      :ok = Recorder.append(path, tool_turn())

      assert {:ok, entries} = Recorder.read(path)
      assert {:ok, ordered} = Session.Log.order(entries)

      assert {effects, _state} =
               Replay.run(ordered,
                 model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
               )

      assert trace(effects) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:run_tools, ["c1", "c2"]},
               {:emit, [2, 3]},
               {:call_model, [:user, :assistant, :tool_result, :tool_result]},
               {:emit, [4]},
               {:halt, :stop}
             ]
    end

    # Ids included, which is only assertable because they are injected from the log.
    # A step that emitted its entries in another order, or with other seqs, fails
    # here on the entry rather than on a count.
    test "the replayed log is the recorded log", %{path: path} do
      recorded = tool_turn()
      :ok = Recorder.append(path, recorded)

      assert {:ok, entries} = Recorder.read(path)
      assert {:ok, ordered} = Session.Log.order(entries)
      assert {_effects, state} = Replay.run(ordered)
      assert State.entries(state) == ordered
    end

    # Not a round trip in the strict sense: the log that goes in has been through
    # JSON and back, so what is compared is a decoded log against entries built from
    # decoded messages. That is the comparison worth making — it is the stored form
    # the next session reads.
    test "a log that never touched a file replays to itself as well" do
      recorded = tool_turn()

      assert {_effects, state} = Replay.run(recorded)
      assert State.entries(state) == recorded
    end

    test "a session ending mid-turn replays as far as it got", %{path: path} do
      :ok = Recorder.append(path, Enum.take(tool_turn(), 2))

      assert {:ok, entries} = Recorder.read(path)
      assert {:ok, ordered} = Session.Log.order(entries)
      assert {effects, _state} = Replay.run(ordered)

      assert trace(effects) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:run_tools, ["c1", "c2"]}
             ]
    end

    # 3.2's finding, felt: the log records what a message was produced by and not
    # what the next call should use. So a replay of a log recorded on Bedrock calls
    # whatever its own options name, and the two disagreeing is the finding.
    test "the model a replay calls comes from its options rather than from the log" do
      logged = fixture_log("test/fixtures/session_bedrock_tools.jsonl")
      recorded = Enum.find(logged, &match?(%Entry.AssistantMessage{}, &1))

      assert {effects, _state} =
               Replay.run(logged,
                 model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
               )

      assert [called | _rest] = for({:call_model, _context, model} <- effects, do: model)
      assert called.id == "qwen3-8b"
      assert Entry.message(recorded).model != "qwen3-8b"
    end
  end

  # Synthetic legacy logs preserve both providers' tool ID conventions and
  # exercise opaque signature round trips without publishing recorded sessions.
  describe "synthetic provider logs" do
    @fixtures %{
      anthropic: "test/fixtures/session_anthropic_tools.jsonl",
      bedrock: "test/fixtures/session_bedrock_tools.jsonl"
    }

    for {provider, path} <- @fixtures do
      test "#{provider}'s log replays to the effects it recorded" do
        logged = fixture_log(unquote(path))

        assert {effects, state} = Replay.run(logged, model: recorded_model(logged))

        assert named_trace(effects) == [
                 {:emit, [0]},
                 {:call_model, [:user]},
                 {:emit, [1]},
                 {:run_tools, ["get_weather", "get_weather"]},
                 {:emit, [2, 3]},
                 {:call_model, [:user, :assistant, :tool_result, :tool_result]},
                 {:emit, [4]},
                 {:halt, :stop}
               ]

        assert State.entries(state) == logged
      end

      test "#{provider}'s thinking block keeps its signature all the way to the retry" do
        logged = fixture_log(unquote(path))

        assert {effects, _state} = Replay.run(logged, model: recorded_model(logged))

        assert [_first, second] =
                 for({:call_model, context, _model} <- effects, do: context)

        assert [thinking] =
                 for(
                   %Message.Assistant{} = message <-
                     Session.to_api_context(second, :continuation).messages,
                   block <- message.content,
                   is_struct(block, Content.Thinking),
                   do: block
                 )

        assert thinking.thinking != ""
        assert thinking.signature == "dummy-signature-#{unquote(provider)}"
      end
    end

    test "the two providers' logs differ in the tool ids they were assigned" do
      ids =
        for {_provider, path} <- @fixtures do
          logged = fixture_log(path)

          for %Entry.AssistantMessage{message: message} <- logged,
              call <- Message.tool_calls(message),
              do: call.id
        end

      assert [[_, _], [_, _]] = ids
      assert Enum.uniq(List.flatten(ids)) == List.flatten(ids)
    end
  end

  describe "the derivation's blind spot" do
    # Why the trace is asserted and not just the entries. Handing the core one batch
    # or two halves of it produces byte-identical entries, because the entries are
    # the same results in the same order with the same seqs. What differs is that
    # the first half leaves a call unanswered, so the core asks for it again rather
    # than calling the model — visible in the trace and nowhere else.
    test "one batch and two halves of it record the same entries" do
      recorded = tool_turn()
      [user, model, batch, final] = Replay.inputs(recorded)
      {:tool_results, [first, second]} = batch

      split = [user, model, {:tool_results, [first]}, {:tool_results, [second]}, final]

      assert {whole, whole_state} = Replay.run(recorded)
      assert {pieces, piece_state} = step_all(split)

      assert State.entries(whole_state) == State.entries(piece_state)

      assert trace(whole) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:run_tools, ["c1", "c2"]},
               {:emit, [2, 3]},
               {:call_model, [:user, :assistant, :tool_result, :tool_result]},
               {:emit, [4]},
               {:halt, :stop}
             ]

      assert trace(pieces) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:run_tools, ["c1", "c2"]},
               {:emit, [2]},
               {:run_tools, ["c2"]},
               {:emit, [3]},
               {:call_model, [:user, :assistant, :tool_result, :tool_result]},
               {:emit, [4]},
               {:halt, :stop}
             ]
    end
  end

  describe "a halt is the end of a turn" do
    # The plan called `:halt` absorbing. It is, for every reason that is not an
    # error: the leaf is an assistant message, so there is nothing outstanding and
    # nothing owed, and `:resume` says so however many times it is asked.
    property "a halt with a stop reason stays halted" do
      check all(
              reason <- member_of(@quiet_halts),
              turns <- integer(0..3)
            ) do
        entries =
          closed_turns(turns) ++
            [assistant_entry(2 * turns, stop_reason: reason)]

        assert {effects, state} = Replay.run(entries)
        assert List.last(effects) == {:halt, reason}

        assert {[], resumed} = Core.step(state, :resume)
        assert {[], ^resumed} = Core.step(resumed, :resume)
      end
    end

    # A failed turn halts on its error and leaves the error entry as the leaf. `:resume`
    # reads that leaf as a call to make again — the fold drops error entries, so what
    # goes out is the history that failed and not the failure.
    test "a turn that failed halts, and a resume calls again" do
      assert {effects, state} = Replay.run(failed_turn())
      assert {:halt, {:error, %Error{type: :transport}}} = List.last(effects)

      # The call re-asks the question rather than continuing the half-finished
      # answer, because the fold drops the partial message along with the error
      # entry. Asserted here rather than only in `session_test.exs` because this is
      # the path that made it matter: a partial ending in whitespace, which is most
      # of them, is a 400 on both providers as the final message of a request.
      assert {[:call_model], state} = Core.step(state, :resume)
      context = State.context(state)

      assert context
             |> Session.to_api_context(:continuation)
             |> Map.fetch!(:messages)
             |> Enum.map(&Message.text/1) == ["hi"]
    end

    # The core decides a generation failed, in `model_result/2`; the fold decides a
    # message is not worth sending, in `Message.failed?/1`. Two readings of one
    # question, so they are pinned to agree rather than left to drift — an error
    # entry with a surviving partial beside it is the unresumable session above.
    #
    # Two members are documented exceptions and are excluded. `:pending`: the core
    # treats it as a failure defensively, and the fold must not, because it is the
    # struct default and so what a hand-assembled prefill carries. `:context_overflow`:
    # the fold drops it, and the core records no error entry because the stop reason
    # is the refusal — the test below is what pins it.
    property "the core records an error for exactly the generations the fold drops" do
      check all(
              reason <-
                member_of([:stop, :max_tokens, :refusal, :aborted, :error, :tool_use]),
              calls? <- boolean()
            ) do
        content = if calls?, do: [Content.tool_call("c1", "read", %{})], else: [Content.text("x")]
        message = Message.assistant(content, stop_reason: reason)

        state =
          State.new(
            session_id: "s1",
            model: Replay.default_model()
          )

        {effects, _state} = Core.step(state, {:model_result, message})
        [{:emit, emitted} | _rest] = effects

        recorded_error? = Enum.any?(emitted, &match?(%Entry.Error{}, &1))

        dropped? =
          [assistant_entry(0, stop_reason: reason, content: content)]
          |> Session.context()
          |> Map.fetch!(:entries)
          |> Enum.empty?()

        assert recorded_error? == dropped?
        assert dropped? == Message.failed?(message)
      end
    end

    # A failed turn records its error twice, on the assistant message and again as
    # an error entry, which 3.2 recorded as redundant-but-deliberate. Replay is what
    # settles which copy is authoritative: `inputs/1` reads the message, so the
    # message's error is what the replayed error entry carries. A log whose two
    # copies disagree is not one this core could have written, and the entry
    # comparison is what says so.
    test "a failed generation's error is read off the message, not off the error entry" do
      [user, assistant, _error] = failed_turn()
      disagreeing = [user, assistant, error_entry(2, Error.new(:protocol, message: "?"))]

      assert {_effects, state} = Replay.run(disagreeing)
      assert [_user, _assistant, replayed] = State.entries(state)
      assert replayed.error == transport_error()
      refute State.entries(state) == disagreeing
    end

    # A session with no compactor halts on an overflow the way it halts on any other
    # stop, and the halt is the last effect either way — so the log a refused
    # history leaves is a log a replay of it stops at the same place in.
    test "an overflow with nobody to compact it halts on the stop reason" do
      log = with_seqs([user_entry(0, "hi"), overflowed_entry(1)])

      assert {effects, state} = Replay.run(log)
      assert State.entries(state) == log

      assert trace(effects) == [
               {:emit, [0]},
               {:call_model, [:user]},
               {:emit, [1]},
               {:halt, :context_overflow}
             ]
    end
  end

  describe "determinism" do
    # 3.2's purity test over one input, scaled to a conversation. Two replays of one
    # log agree in every effect and every entry, which is the claim that makes an
    # asserted trace meaningful at all.
    property "a log replays to the same effects every time" do
      check all(inputs <- conversation()) do
        {effects, state} = step_all(inputs)
        {again, state_again} = step_all(inputs)

        assert effects == again
        assert State.entries(state) == State.entries(state_again)
      end
    end

    # And the inverse: the log a conversation produced holds enough to say what its
    # inputs were. The effects the derived inputs replay to are the effects the
    # original inputs produced, so `inputs/1` recovers the batching and not merely
    # the messages — the blind spot above is what makes that worth asserting.
    property "a conversation's log replays to the effects the conversation produced" do
      check all(inputs <- conversation()) do
        {effects, state} = step_all(inputs)
        recorded = State.entries(state)

        {replayed, replayed_state} = Replay.run(recorded)

        assert trace(replayed) == trace(effects)
        assert State.entries(replayed_state) == recorded
      end
    end
  end

  # A user message, some tool-using turns, then a plain answer. Tool call ids are
  # unique across the whole conversation, because pairing a result to a call is by
  # id and a repeat would make an answered call look outstanding.
  defp conversation do
    gen all(
          turns <- list_of(integer(1..3), max_length: 3),
          reason <- member_of(@quiet_halts)
        ) do
      tool_turns =
        turns
        |> Enum.with_index()
        |> Enum.flat_map(fn {count, turn} ->
          calls = for index <- 1..count, do: Content.tool_call("c#{turn}_#{index}", "read", %{})
          results = for call <- calls, do: Message.tool_result(call.id, call.name, "out")

          [
            {:model_result, Message.assistant(calls, stop_reason: :tool_use)},
            {:tool_results, results}
          ]
        end)

      final = {:model_result, Message.assistant([Content.text("done")], stop_reason: reason)}

      [{:user_message, Message.user("hi")}] ++ tool_turns ++ [final]
    end
  end

  # A model that asked for two tools, both answered, then answered in prose. The
  # shape a whole turn leaves in a log.
  defp tool_turn(opts \\ []) do
    content = Keyword.get(opts, :result_content, "file contents")

    calls = [
      Content.tool_call("c1", "read", %{"path" => "mix.exs"}),
      Content.tool_call("c2", "ls", %{})
    ]

    [
      user_entry(0, "read it and list the directory"),
      assistant_entry(1, stop_reason: :tool_use, content: calls),
      tool_result_entry(2, "c1", "read", content),
      tool_result_entry(3, "c2", "ls", "mix.exs lib test"),
      assistant_entry(4, stop_reason: :stop, content: [Content.text("two files")])
    ]
    |> with_seqs()
  end

  # A generation that died mid-stream: the partial message carrying the error, and
  # the error entry the core wrote beside it. Faithful in the way a hand-built log
  # has to be told to be — both copies of the error are the same one.
  defp failed_turn do
    error = transport_error()

    [
      user_entry(0, "hi"),
      assistant_entry(1,
        stop_reason: :error,
        content: [Content.text("half an ans")],
        error: error
      ),
      error_entry(2, error)
    ]
  end

  defp transport_error, do: Error.new(:transport, message: "socket closed")

  # `turns` closed user/assistant pairs, so the property can vary how much history
  # precedes the halt it is asserting about.
  defp closed_turns(turns) do
    Enum.flat_map(1..turns//1, fn turn ->
      [
        user_entry(2 * turn - 2, "turn #{turn}"),
        assistant_entry(2 * turn - 1, stop_reason: :stop)
      ]
    end)
  end

  # Inputs the log did not supply, stepped through the module under test rather than
  # through a second driver beside it: a determinism property comparing two runs is
  # only about the core if both runs seed their state the same way `Replay.run/2` does.
  defp step_all(inputs) do
    Replay.run_inputs([session_id: "s1"], inputs)
  end

  defp fixture_log(path) do
    assert {:ok, entries} = Recorder.read(path)
    assert {:ok, ordered} = Session.Log.order(entries)

    ordered
  end

  # The provider and model the log says produced it, as call options. A replay's
  # options do not come from the log (3.2's finding, and the test for it above), so a
  # fixture recorded against one provider has to be replayed with that provider named
  # or the `:call_model` effects would carry the default model.
  #
  # The recorded model *id* is what the struct carries, and it is read back out of the
  # log so a fixture is replayed against the model that answered it. The provider
  # module is `Pea.API.LocalMessages` whatever the log says, because a replay answers
  # `:call_model` from the log and never calls the provider — the module is an atom on
  # a struct here, not a service anything reaches.
  defp recorded_model(logged) do
    Enum.find_value(logged, fn
      %Entry.AssistantMessage{message: message} ->
        Pea.Model.new(Pea.API.LocalMessages, message.model)

      _entry ->
        nil
    end)
  end

  # `trace/1` with tool-call ids replaced by tool names, since a real log's call ids
  # are whatever the provider minted. Everything else — the order, the grouping of each emit, the conversation
  # each call is made with, the halt — is asserted exactly as it is above.
  defp named_trace(effects) do
    Enum.map(effects, fn
      {:run_tools, calls} -> {:run_tools, Enum.map(calls, & &1.name)}
      effect -> summarise(effect)
    end)
  end

  # One line per effect, saying the thing a reader wants to check: which entries
  # were emitted, what conversation each call was made with, which tools ran, and
  # how the turn ended.
  defp trace(effects), do: Enum.map(effects, &summarise/1)

  defp summarise({:emit, entries}), do: {:emit, Enum.map(entries, & &1.seq)}
  defp summarise({:run_tools, calls}), do: {:run_tools, Enum.map(calls, & &1.id)}
  defp summarise({:halt, reason}), do: {:halt, reason}

  defp summarise({:call_model, context, _model}) do
    {:call_model,
     context
     |> Session.to_api_context(:continuation)
     |> Map.fetch!(:messages)
     |> Enum.map(& &1.role)}
  end

  defp summarise({:compact, entries}), do: {:compact, Enum.map(entries, & &1.seq)}
end
