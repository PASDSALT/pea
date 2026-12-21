defmodule Pea.CoreTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Pea.Test.EntryFixtures

  alias Pea.Compactor.Summary
  alias Pea.Core.State
  alias Pea.Session.Entry
  alias Pea.{Content, Core, Error, Message, Session, Usage}

  doctest Pea.Core

  # Every stop reason that ends a turn without anything having gone wrong, and the
  # halt it produces. `t:Pea.Message.stop_reason/0` minus the members handled
  # elsewhere: `:tool_use` continues, `:error`/`:pending` are failures, and
  # `:context_overflow` is the compactor's trigger.
  @quiet_halts [:stop, :max_tokens, :refusal, :aborted]

  # The window the compacting tests run against — see `compacting_state/1`.
  @window 2_000

  # What a strategy hands back as its message, for the tests that hand a compaction
  # in without running one.
  @summary "six greetings"

  describe "{:user_message, _}" do
    # The effect order is the contract: the entry is emitted *before* the call goes
    # out, so a request is never in flight against a history that was not recorded.
    # That is what the two-element pattern below asserts.
    test "records the message, then asks for a completion" do
      state = state()

      assert {[{:emit, [entry]}, :call_model], state} =
               Core.step(state, {:user_message, Message.user("hi")})

      context = State.context(state)
      model = State.model(state)

      assert %Entry.UserMessage{seq: 0, session_id: "s1"} = entry
      assert Message.text(entry.message) == "hi"
      assert context.session_id == "s1"

      assert Session.to_api_context(context, :continuation).messages |> Enum.map(&Message.text/1) ==
               ["hi"]

      assert model.id == "qwen3-8b"
      assert State.entries(state) == [entry]
    end

    test "the new entry hangs off the log it was given" do
      state = state(entries: [user_entry(0, "first")])

      assert {[{:emit, [entry]}, _call], _state} =
               Core.step(state, {:user_message, Message.user("second")})

      assert %Entry.UserMessage{seq: 1} = entry
    end

    test "the new entry's seq is one past the leaf's" do
      state = state(entries: log(2))

      assert {[{:emit, [entry]}, _call], _state} =
               Core.step(state, {:user_message, Message.user("third")})

      assert entry.seq == 2
    end
  end

  describe "seq" do
    test "a turn numbers its entries from 0" do
      call = Content.tool_call("c1", "read")

      {_effects, state} = Core.step(state(), {:user_message, Message.user("read it")})

      {_effects, state} =
        Core.step(state, {:model_result, Message.assistant([call], stop_reason: :tool_use)})

      {_effects, state} =
        Core.step(state, {:tool_results, [Message.tool_result("c1", "read", "file contents")]})

      {_effects, state} =
        Core.step(
          state,
          {:model_result, Message.assistant([Content.text("done")], stop_reason: :stop)}
        )

      assert state |> State.entries() |> Enum.map(&{&1.type, &1.seq}) == [
               user_message: 0,
               assistant_message: 1,
               tool_result: 2,
               assistant_message: 3
             ]
    end
  end

  describe "{:notification, _, _}" do
    test "records the notification, then asks for a completion" do
      state = state()

      assert {[{:emit, [entry]}, :call_model], state} =
               Core.step(state, {:notification, "ci", [Content.text("build finished")]})

      context = State.context(state)

      assert %Entry.Notification{seq: 0, session_id: "s1", source: "ci"} =
               entry

      assert entry.content == [Content.text("build finished")]

      assert Session.to_api_context(context, :continuation).messages |> Enum.map(&Message.text/1) ==
               ["[notification from ci]build finished"]

      assert State.entries(state) == [entry]
    end

    test "a log ending on a notification resumes with a model call" do
      notification =
        Entry.notification(session_id: "s1", source: "ci", content: "done")

      assert {[:call_model], _state} =
               state(entries: [notification]) |> Core.step(:resume)
    end

    # The compactor is asked before the call, exactly as it is for a user message: a
    # notification that arrives at a full window is compacted around, not sent over it.
    test "compacts first when the history is due" do
      state = compacting_state(entries: long_history(3))

      assert {[{:emit, [%Entry.Notification{}]}, :compact], _state} =
               Core.step(state, {:notification, "ci", [Content.text("build finished")]})
    end
  end

  describe "{:model_result, _} that ends the turn" do
    test "records the message and halts with its own reason" do
      for reason <- @quiet_halts do
        message = Message.assistant([Content.text("bye")], stop_reason: reason)

        assert {[{:emit, [entry]}, halt], state} =
                 state() |> Core.step({:model_result, message})

        assert %Entry.AssistantMessage{seq: 0} = entry
        assert entry.message == message
        assert halt == {:halt, reason}
        assert State.entries(state) == [entry]
      end
    end

    # An abort is somebody's decision, not a fault. The codec persists the stop
    # reason, so the log says what happened without an error entry claiming a break.
    test "an abort records no error entry, even carrying an error" do
      error = Error.new(:aborted, message: "cancelled")
      message = Message.assistant([], stop_reason: :aborted, error: error)

      assert {[{:emit, [%Entry.AssistantMessage{}]}, {:halt, :aborted}], _state} =
               state() |> Core.step({:model_result, message})
    end
  end

  # The core does not retry. Whether a failure is worth another call is the
  # interpreter's decision, made before the result reaches the core, so a failure
  # that arrives here is one the turn ends on.
  describe "{:model_result, _} that failed" do
    test "records the message as it arrived, then the failure, and halts with it" do
      error = Error.new(:transport, message: "socket closed")

      message =
        Message.assistant([Content.text("partial")], stop_reason: :error, error: error)

      assert {[{:emit, [message_entry, error_entry]}, {:halt, {:error, halted}}], state} =
               state() |> Core.step({:model_result, message})

      assert %Entry.AssistantMessage{seq: 0} = message_entry
      assert Message.text(message_entry.message) == "partial"
      assert %Entry.Error{seq: 1, phase: "call_model"} = error_entry
      assert error_entry.error == error
      assert halted == error
      assert State.entries(state) == [message_entry, error_entry]
    end

    test "every kind of failure halts the same way" do
      errors = [
        Error.new(:http, status: 401, message: "Invalid API Key"),
        Error.new(:overloaded, status: 529, provider_code: "overloaded_error"),
        Error.new(:crash, message: "the request process died")
      ]

      for error <- errors do
        message = Message.assistant([], stop_reason: :error, error: error)

        assert {[{:emit, [_message, _error]}, {:halt, {:error, halted}}], _state} =
                 state() |> Core.step({:model_result, message})

        assert halted == error
      end
    end

    # Pea.API.Messages.Translator never produces either shape — a stream with no
    # stop reason becomes `:error` with a `:protocol` error attached. These are the
    # readings if one arrives anyway.
    test "a failure with no error attached is a protocol failure" do
      message = Message.assistant([], stop_reason: :error)

      assert {[{:emit, [_message, entry]}, {:halt, {:error, error}}], _state} =
               state() |> Core.step({:model_result, message})

      assert %Error{type: :protocol} = error
      assert entry.error.message =~ "no error attached"
    end

    test "a still-pending message is a protocol failure" do
      message = Message.assistant([Content.text("half")], stop_reason: :pending)

      assert {[{:emit, [_message, entry]}, {:halt, {:error, error}}], _state} =
               state() |> Core.step({:model_result, message})

      assert %Error{type: :protocol} = error
      assert entry.error.message =~ "without a stop reason"
    end
  end

  describe "{:model_result, _} asking for tools" do
    test "records the message, then asks for its calls to be run" do
      calls = [
        Content.tool_call("c1", "read", %{"path" => "mix.exs"}),
        Content.tool_call("c2", "ls")
      ]

      message = Message.assistant(calls, stop_reason: :tool_use)

      assert {[{:emit, entries}, {:run_tools, ran}], state} =
               state() |> Core.step({:model_result, message})

      assert [%Entry.AssistantMessage{seq: 0}] = entries
      assert ran == calls
      assert State.entries(state) == entries
    end

    # Nothing to run and nothing to send back, so the turn cannot continue. Unlike
    # an empty tool-result batch, this is not recoverable by trying again.
    test "asking for tools without naming any is a protocol failure" do
      message = Message.assistant([Content.text("um")], stop_reason: :tool_use)

      assert {[{:emit, [_message, entry]}, {:halt, {:error, error}}], _state} =
               state() |> Core.step({:model_result, message})

      assert %Error{type: :protocol} = error
      assert %Entry.Error{phase: "call_model"} = entry
      assert error.message =~ "named none"
    end

    property "however many calls a model makes, the entries stay valid" do
      check all(count <- integer(1..8)) do
        calls = Enum.map(1..count, &Content.tool_call("c#{&1}", "read"))
        message = Message.assistant(calls, stop_reason: :tool_use)

        assert {[{:emit, entries}, {:run_tools, ran}], state} =
                 state() |> Core.step({:model_result, message})

        assert Enum.count(entries) == 1
        assert ran == calls
        assert Session.Log.valid?(State.entries(state))
      end
    end
  end

  describe "{:tool_results, _}" do
    test "records each result, then asks for the next completion" do
      call = Content.tool_call("c1", "read")

      state =
        state(
          entries: [
            user_entry(0, "read it"),
            assistant_entry(1, stop_reason: :tool_use, content: [call])
          ]
        )

      results = [Message.tool_result("c1", "read", "file contents")]

      assert {[{:emit, [entry]}, :call_model], state} =
               Core.step(state, {:tool_results, results})

      context = State.context(state)

      assert %Entry.ToolResult{seq: 2, tool_call_id: "c1", name: "read"} =
               entry

      assert entry.content == [Pea.Content.text("file contents")]
      assert Enum.count(State.entries(state)) == 3

      # The fold pairs a result against the assistant message's tool-call blocks and
      # drops one whose call it cannot find. So a log that records the message is the
      # only one whose results survive.
      assert Session.to_api_context(context, :continuation).messages |> Enum.map(& &1.role) ==
               [:user, :assistant, :tool_result]
    end

    test "a batch is recorded in the order it came back" do
      state = state(entries: batch_entries())

      results = [
        Message.tool_result("c1", "read", "one"),
        Message.tool_result("c2", "ls", "two")
      ]

      assert {[{:emit, entries}, _call], state} = Core.step(state, {:tool_results, results})

      assert Enum.map(entries, & &1.tool_call_id) == ["c1", "c2"]
      assert Enum.map(entries, & &1.seq) == [2, 3]
      assert Session.Log.valid?(State.entries(state))
    end

    # Every provider rejects a request whose tool-use message has a block no result
    # answers, so half a batch cannot be sent — it is recorded, and the rest asked
    # for again.
    test "part of a batch asks for the rest instead of calling the model" do
      state = state(entries: batch_entries())
      results = [Message.tool_result("c1", "read", "one")]

      assert {[{:emit, [entry]}, {:run_tools, [call]}], _state} =
               Core.step(state, {:tool_results, results})

      assert entry.tool_call_id == "c1"
      assert call.id == "c2"
    end

    test "a failed tool run is recorded as one" do
      state = state(entries: batch_entries())
      results = [Message.tool_result("c1", "read", "boom", error?: true)]

      assert {[{:emit, [entry]}, _call], _state} = Core.step(state, {:tool_results, results})
      assert entry.error?
    end

    # A runner given a non-empty batch owes a result per call, so this should not
    # happen. The recoverable reading is the right one: the calls are still
    # unanswered in the log, so `:resume` offers them again. An error entry here
    # would make a resumable session permanently a failed one.
    test "an empty batch changes nothing at all" do
      state = state(entries: batch_entries())

      assert {[], ^state} = Core.step(state, {:tool_results, []})
    end
  end

  describe "{:interrupted, _, _}" do
    test "a partial answer is recorded with the stop reason it had, then the interruption" do
      partial = Message.assistant([Content.text("Reading ")], stop_reason: :aborted)

      assert {[{:emit, entries}, {:halt, :aborted}], state} =
               state() |> Core.step({:interrupted, partial, []})

      assert [%Entry.AssistantMessage{} = assistant, %Entry.Interruption{}] = entries
      assert assistant.message == partial
      assert Enum.map(entries, & &1.seq) == [0, 1]
      assert Session.Log.valid?(State.entries(state))
    end

    # The one case a cancel does not prevent: a generation that finished its tool_use
    # message in the race. The calls are recorded because the message that carries them
    # is, and then answered here, because nothing is going to run them.
    test "a partial carrying tool calls answers every one of them" do
      calls = [Content.tool_call("c1", "bash", %{"cmd" => "ls"}), Content.tool_call("c2", "read")]
      partial = Message.assistant(calls, stop_reason: :tool_use)

      assert {[{:emit, entries}, {:halt, :aborted}], state} =
               state() |> Core.step({:interrupted, partial, []})

      assert Enum.map(entries, & &1.type) ==
               [
                 :assistant_message,
                 :tool_result,
                 :tool_result,
                 :interruption
               ]

      assert [_, first, second, _] = entries
      assert Enum.map([first, second], & &1.tool_call_id) == ["c1", "c2"]
      assert Enum.all?([first, second], & &1.error?)

      assert first.content == [
               Pea.Content.text("bash: the user interrupted the turn before this call answered")
             ]

      assert Session.Log.valid?(State.entries(state))
    end

    # An interrupt during `:executing_tools`: the calls were recorded by the turn that
    # asked for them, and the batch died holding them.
    test "an outstanding batch is answered without a message being recorded" do
      state = state(entries: batch_entries())

      assert {[{:emit, entries}, {:halt, :aborted}], state} =
               Core.step(state, {:interrupted, nil, []})

      assert Enum.map(entries, & &1.type) == [:tool_result, :tool_result, :interruption]
      assert Enum.map(entries, & &1.seq) == [2, 3, 4]
      assert Session.Log.valid?(State.entries(state))
    end

    # A batch that came back in the race is not thrown away: those results are real, and
    # the log must not say a call was interrupted when it ran.
    test "results handed in are recorded as themselves, and only the rest are cancelled" do
      state = state(entries: batch_entries())
      results = [Message.tool_result("c1", "read", "one")]

      assert {[{:emit, [answered, cancelled, _interruption]}, {:halt, :aborted}], _state} =
               Core.step(state, {:interrupted, nil, results})

      assert %Entry.ToolResult{
               tool_call_id: "c1",
               content: [%Pea.Content.Text{text: "one"}],
               error?: false
             } = answered

      assert %Entry.ToolResult{tool_call_id: "c2", error?: true} = cancelled
      assert [%Pea.Content.Text{text: text}] = cancelled.content
      assert text =~ "the user interrupted the turn"
    end

    # An interrupt that raced the turn to its end, or one during `:compacting`: nothing
    # to record but where it happened, and it still records that.
    test "an interrupt with nothing to record still hangs a marker off the log" do
      state = state(entries: [user_entry(0, "hi")])

      assert {[{:emit, [entry]}, {:halt, :aborted}], _state} =
               Core.step(state, {:interrupted, nil, []})

      assert %Entry.Interruption{seq: 1, session_id: "s1"} = entry
    end

    # The reason the marker is worth an entry: a resumed session reads it as a leaf that
    # owes nothing, so a restart does not call the model again about a turn the user
    # stopped, and does not re-run the tool it cancelled.
    test "a log ending in one is owed nothing" do
      state = state(entries: batch_entries())

      assert {[{:emit, entries}, _halt], state} = Core.step(state, {:interrupted, nil, []})
      assert {[], ^state} = Core.step(state, :resume)
      refute Enum.any?(entries, &is_struct(&1, Entry.Error))
    end
  end

  describe "{:queued, _}" do
    test "records each input in order, one emit each, then asks for one completion" do
      queued = [
        {:user_message, Message.user("also check the tests")},
        {:notification, "ci", [Content.text("build finished")]},
        {:user_message, Message.user("and the docs")}
      ]

      assert {[{:emit, [first]}, {:emit, [second]}, {:emit, [third]}, :call_model], state} =
               Core.step(state(), {:queued, queued})

      assert [%Entry.UserMessage{seq: 0}, %Entry.Notification{seq: 1}, %Entry.UserMessage{seq: 2}] =
               [first, second, third]

      assert State.entries(state) == [first, second, third]
    end

    test "compacts first when the history is due" do
      state = compacting_state(entries: long_history(3))

      queued = [
        {:user_message, Message.user("one")},
        {:notification, "ci", [Content.text("two")]}
      ]

      assert {[{:emit, [%Entry.UserMessage{}]}, {:emit, [%Entry.Notification{}]}, :compact],
              _state} = Core.step(state, {:queued, queued})
    end
  end

  describe "compacting before a call" do
    # The proactive trigger: the strategy is handed the folded history with the
    # message just appended, measures it against its own window, and says it is over.
    test "a history past the strategy's mark is compacted instead of sent" do
      state = compacting_state(entries: long_history(6))

      assert {[{:emit, [entry]}, :compact], state} =
               Core.step(state, {:user_message, Message.user("and now?")})

      entries = State.context(state).entries

      assert %Entry.UserMessage{seq: 12} = entry

      # The whole folded history, the message just appended included: which of it
      # survives is the strategy's decision and nothing the core narrows first.
      assert Enum.map(entries, & &1.seq) == Enum.to_list(0..12)
    end

    test "a session with no compactor sends the same history anyway" do
      state = compacting_state(entries: long_history(6), compactor: nil)

      assert {[{:emit, [_entry]}, :call_model], _state} =
               Core.step(state, {:user_message, Message.user("and now?")})
    end

    # A compactor named bare states no window, so the strategy's own reading has no
    # room and nothing is over it. The same measured history the test above compacts
    # goes out untouched here, which is what makes a windowless session reactive-only:
    # it spends a refused call instead of a number the caller did not have.
    test "a compactor with no window is not asked before the call" do
      state = compacting_state(entries: long_history(6), compactor: Summary)

      assert {[{:emit, [_entry]}, :call_model], _state} =
               Core.step(state, {:user_message, Message.user("and now?")})
    end

    # What this test says is that the ask happens on the history's size alone, and
    # the strategy is handed the whole context.
    test "a history over the mark is handed over whole" do
      state = compacting_state(entries: long_history(3))

      assert {[{:emit, [_entry]}, :compact], state} =
               Core.step(state, {:user_message, Message.user("and now?")})

      entries = State.context(state).entries

      assert Enum.map(entries, & &1.seq) == Enum.to_list(0..6)
    end
  end

  describe "compacting after the provider refuses the history" do
    # The reactive trigger acts on the provider's word alone, and only when that word
    # can mean nothing else: a `:context_overflow` stop or an error stamped `true`. The
    # strategy is not asked — the provider has counted the tokens.
    test "a :context_overflow stop compacts" do
      assert {[{:emit, [entry]}, :compact], state} =
               compacting_state(entries: awaiting_reply(6))
               |> Core.step({:model_result, overflowed_message()})

      entries = State.context(state).entries

      assert %Entry.AssistantMessage{seq: 13} = entry

      # The generation that overflowed is not in what the strategy is handed:
      # `Pea.Session.context/2` drops a failed assistant message, and the strategy is
      # given the fold rather than the log.
      assert Enum.map(entries, & &1.seq) == Enum.to_list(0..12)
    end

    test "an ordinary :max_tokens stop is still a halt" do
      message =
        Message.assistant([Content.text("half a sen")],
          stop_reason: :max_tokens,
          raw_stop_reason: "max_tokens"
        )

      assert {[{:emit, [_entry]}, {:halt, :max_tokens}], _state} =
               compacting_state(entries: awaiting_reply(6)) |> Core.step({:model_result, message})
    end

    test "an error that can only mean the history compacts on its own" do
      assert {[{:emit, [_assistant, _error]}, :compact], _state} =
               compacting_state(entries: awaiting_reply(6))
               |> Core.step({:model_result, refused(:context_overflow)})
    end

    # A generic 400 is what both cloud services answer a too-long history with, and
    # also what they answer a malformed request with, so the provider stamps `false`.
    # The history here *is* past the strategy's mark — the pre-flight test above
    # compacts the same one — so the halt is not the strategy's answer: the code is
    # halted on as any other 400 is, whatever the history's size.
    test "a code that does not mean the window halts" do
      state = compacting_state(entries: awaiting_reply(6))

      assert {[{:emit, [_assistant, _error]}, {:halt, {:error, %Error{} = error}}], _state} =
               Core.step(state, {:model_result, refused(:http)})

      # The type is kept on the error for a caller that reads it.
      assert error.type == :http
    end

    test "the same code on a history nowhere near the mark halts the same way" do
      state = state(entries: short_history(6), compactor: Summary)

      assert {[{:emit, [_assistant, _error]}, {:halt, {:error, %Error{}}}], _state} =
               Core.step(state, {:model_result, refused(:http)})
    end

    # The other half of the windowless session, and the trigger it has left. A code
    # stamped `true` is acted on as it stands, so the strategy is handed a history
    # its own reading could never have called too large — the provider counted it.
    test "a compactor with no window is asked on a refusal that means the window" do
      state = compacting_state(entries: awaiting_reply(6), compactor: Summary)

      assert {[{:emit, [_assistant, _error]}, :compact], state} =
               Core.step(state, {:model_result, refused(:context_overflow)})

      entries = State.context(state).entries

      # The whole history, and the refusal's error entry after it: the fold drops the
      # generation that failed and keeps the error beside it.
      assert Enum.take(Enum.map(entries, & &1.seq), 13) == Enum.to_list(0..12)
    end

    test "a session with no compactor halts on the refusal" do
      state = compacting_state(entries: awaiting_reply(6), compactor: nil)

      assert {[{:emit, [_assistant, _error]}, {:halt, {:error, %Error{}}}], _state} =
               Core.step(state, {:model_result, refused(:context_overflow)})
    end
  end

  describe "{:compaction, _}" do
    test "the summary becomes an entry, and the turn carries on from it" do
      {[_emit, :compact], state} =
        compacting_state(entries: awaiting_reply(6))
        |> Core.step({:model_result, overflowed_message()})

      assert {[{:emit, [entry]}, :call_model], state} =
               Core.step(state, {:compaction, {:ok, @summary, usage()}})

      assert %Entry.Compaction{seq: 14, session_id: "s1"} = entry
      assert entry.summary == @summary
      assert entry.usage == usage()

      # What the strategy was not asked for: the name is the module the session was
      # given.
      assert entry.strategy == "summary"
      assert State.entries(state) |> List.last() == entry

      # The compaction replaces everything before it, the overflowed generation
      # included.
      context = State.context(state)

      assert Enum.map(context.entries, & &1.seq) == [14]

      assert [text] =
               Session.to_api_context(context, :continuation).messages
               |> Enum.map(&Message.text/1)

      assert text =~ @summary
    end

    # The `:noop`, which is not an error and does not have to say anything: there is
    # nothing to append, and the turn falls back to what it would have done without a
    # compactor. Here that is a turn that had already failed, so it halts on its failure.
    test "a :noop halts a turn that had already failed" do
      {[_emit, :compact], state} =
        compacting_state(entries: awaiting_reply(6))
        |> Core.step({:model_result, refused(:context_overflow)})

      assert {[{:halt, {:error, halted}}], _state} = Core.step(state, {:compaction, :noop})

      assert %Error{type: :context_overflow} = halted
    end

    # The other refusal: a stop, not an error. The leaf is the overflowed generation,
    # and a `:noop` halts on it the way a session with no compactor would have.
    test "a :noop after an overflow stop halts on the overflow" do
      {[_emit, :compact], state} =
        compacting_state(entries: awaiting_reply(6))
        |> Core.step({:model_result, overflowed_message()})

      assert {[{:halt, :context_overflow}], _state} = Core.step(state, {:compaction, :noop})
    end

    # The leaf is a user message, so the fallback is the call that was about to be
    # made. The `:noop` emits that call directly: the strategy is not asked again on
    # the way, which is what keeps this from looping.
    test "a :noop before a call lets the call go out, once" do
      {[_emit, :compact], state} =
        compacting_state(entries: long_history(6))
        |> Core.step({:user_message, Message.user("and now?")})

      assert {[:call_model], state} = Core.step(state, {:compaction, :noop})
      context = State.context(state)

      assert Enum.map(context.entries, & &1.seq) == Enum.to_list(0..12)
    end

    # A strategy that failed ends the turn the way a failed generation does: the error
    # is in the log, in its own phase, and the halt carries it. The turn had already
    # failed on an overflow, and the compactor's failure is what it ends on — the
    # overflow is the entry before it.
    test "a failure of the strategy's own is recorded and halts the turn" do
      {[_emit, :compact], state} =
        compacting_state(entries: awaiting_reply(6))
        |> Core.step({:model_result, refused(:context_overflow)})

      error = Error.new(:compactor, message: "could not write /nowhere")

      assert {[{:emit, [entry]}, {:halt, {:error, ^error}}], state} =
               Core.step(state, {:compaction, {:error, error}})

      assert %Entry.Error{seq: 15, phase: "compact", error: ^error} = entry
      assert State.leaf(state) == entry
    end

    # Before a call the context is still under the window, so the error is recorded
    # and the call the turn was about to make goes out.
    test "a failure of the strategy's own before a call is recorded and the call goes out" do
      {[_emit, :compact], state} =
        compacting_state(entries: long_history(6))
        |> Core.step({:user_message, Message.user("and now?")})

      wire = Error.new(:transport, message: "socket closed")

      assert {[{:emit, [%Entry.Error{seq: 13, phase: "compact"}]}, :call_model], state} =
               Core.step(state, {:compaction, {:error, wire}})

      # The error entry is history in the log, not in the fold: the call is made
      # against the history as it stood.
      assert Enum.map(State.context(state).entries, & &1.seq) == Enum.to_list(0..12)
    end

    # One failed attempt per turn: later calls in the same turn go out without asking.
    test "the strategy is not asked again in the turn it failed" do
      {[_emit, :compact], state} =
        compacting_state(entries: long_history(6))
        |> Core.step({:user_message, Message.user("and now?")})

      {_effects, state} =
        Core.step(state, {:compaction, {:error, Error.new(:compactor, message: "no")}})

      call =
        Message.assistant([Content.tool_call("c1", "read")],
          stop_reason: :tool_use,
          usage: Usage.new(input: 9_000)
        )

      {[_emit, {:run_tools, _calls}], state} = Core.step(state, {:model_result, call})

      result = Message.tool_result("c1", "read", "contents")

      assert {[{:emit, [_result]}, :call_model], _state} =
               Core.step(state, {:tool_results, [result]})
    end

    test "a resume after a failed compaction makes the call without asking again" do
      {[_emit, :compact], state} =
        compacting_state(entries: long_history(6))
        |> Core.step({:user_message, Message.user("and now?")})

      {_effects, state} =
        Core.step(state, {:compaction, {:error, Error.new(:compactor, message: "no")}})

      assert {[:call_model], _state} = Core.step(state, :resume)
    end

    test "the next turn asks the strategy again" do
      {[_emit, :compact], state} =
        compacting_state(entries: long_history(6))
        |> Core.step({:user_message, Message.user("and now?")})

      {_effects, state} =
        Core.step(state, {:compaction, {:error, Error.new(:compactor, message: "no")}})

      reply =
        Message.assistant([Content.text("ok")],
          stop_reason: :stop,
          usage: Usage.new(input: 9_000)
        )

      {[_emit, {:halt, :stop}], state} = Core.step(state, {:model_result, reply})

      assert {[{:emit, [_entry]}, :compact], _state} =
               Core.step(state, {:user_message, Message.user("and then?")})
    end
  end

  describe ":resume" do
    test "a session that has not started has nothing to resume" do
      assert {[], _state} = Core.step(state(), :resume)
    end

    test "a user message with no answer asks for a completion" do
      state = state(entries: [user_entry(0, "hi")])

      assert {[:call_model], state} = Core.step(state, :resume)
      context = State.context(state)
      assert Enum.count(context.entries) == 1
    end

    test "a finished turn is left alone" do
      state = state(entries: [user_entry(0, "hi"), assistant_entry(1)])

      assert {[], _state} = Core.step(state, :resume)
    end

    # The fold drops error entries and an empty assistant message renders to
    # nothing, so a retry sends the history that produced the failure rather than
    # the failure itself.
    test "a turn that failed retries the call" do
      state =
        state(
          entries: [
            user_entry(0, "hi"),
            assistant_entry(1, stop_reason: :error, content: []),
            error_entry(2)
          ]
        )

      assert {[:call_model], state} = Core.step(state, :resume)
      context = State.context(state)

      assert Session.to_api_context(context, :continuation).messages |> Enum.map(&Message.text/1) ==
               ["hi"]
    end

    # The wait a `:retry` effect asks for ends in a `:resume`, and that resume goes
    # through the same door every call does: a history past the mark is compacted
    # before it is sent again.
    test "a resume after a failure compacts first when the history is past the mark" do
      entries = awaiting_reply(6)
      leaf = List.last(entries)

      state =
        compacting_state(
          entries:
            entries ++
              [
                assistant_entry(leaf.seq + 1, stop_reason: :error, content: []),
                error_entry(leaf.seq + 2)
              ]
        )

      assert {[:compact], _state} = Core.step(state, :resume)
    end

    # A compaction replaces the history before it, so a log that ends in one is a
    # log waiting on a reply — 6.3 compacts and then calls.
    test "a compaction asks for a completion" do
      compaction =
        Entry.compaction(
          session_id: "s1",
          seq: 1,
          summary: "they said hello",
          strategy: "summary"
        )

      state = state(entries: [user_entry(0, "hi"), compaction])

      assert {[:call_model], state} = Core.step(state, :resume)
      context = State.context(state)
      assert Enum.map(context.entries, & &1.type) == [:compaction]
    end

    test "an unanswered tool call is offered again, as the model asked for it" do
      state = state(entries: batch_entries())

      assert {[{:run_tools, calls}], _state} = Core.step(state, :resume)

      assert calls == [
               Content.tool_call("c1", "read", %{"path" => "mix.exs"}),
               Content.tool_call("c2", "ls", %{})
             ]
    end

    # Pairing is by tool_call_id, so a batch that half finished before a crash
    # resumes with only its unfinished half — even though the leaf is a result.
    test "a half-finished batch resumes with only what is outstanding" do
      state = state(entries: batch_entries() ++ [tool_result_entry(3, "c1", "read")])

      assert {[{:run_tools, [call]}], _state} = Core.step(state, :resume)
      assert call.id == "c2"
    end

    test "a fully answered batch asks for the next completion" do
      state =
        state(
          entries:
            batch_entries() ++
              [
                tool_result_entry(3, "c1", "read"),
                tool_result_entry(4, "c2", "ls")
              ]
        )

      assert {[:call_model], _state} = Core.step(state, :resume)
    end
  end

  describe "purity" do
    # What 3.3 scales up to a whole recorded session. Two runs from the same state
    # with the same input differ in nothing at all, ids included, which is only
    # true because ids are injected rather than minted.
    test "the same state and input produce the same effects and state" do
      for input <- [
            {:user_message, Message.user("hi")},
            {:model_result, Message.assistant([Content.text("bye")], stop_reason: :stop)},
            {:model_result,
             Message.assistant([Content.tool_call("c1", "read")], stop_reason: :tool_use)},
            {:interrupted, Message.assistant([Content.text("Read")], stop_reason: :aborted), []},
            {:model_result, failed_message()},
            :resume
          ] do
        {effects, state} = Core.step(state(), input)
        {again, state_again} = Core.step(state(), input)

        assert effects == again
        assert State.entries(state) == State.entries(state_again)
      end
    end

    # The compaction input is not in the list above because the ids it carries have
    # to be entries of the state's own history, so it cannot share a bare `state()`.
    test "applying the same compaction twice appends the same entry" do
      entries = long_history(6)
      input = {:compaction, {:ok, @summary, usage()}}

      run = fn ->
        compacting_state(entries: entries) |> Core.step(input)
      end

      {effects, state} = run.()
      {again, state_again} = run.()

      assert effects == again
      assert State.entries(state) == State.entries(state_again)
    end

    test "the state handed in is not the state handed back" do
      state = state()

      assert {_effects, next} = Core.step(state, {:user_message, Message.user("hi")})
      assert State.entries(state) == []
      assert Enum.count(State.entries(next)) == 1
    end
  end

  # `:entries` are numbered in the order given.
  defp state(opts \\ []) do
    opts = Keyword.update(opts, :entries, [], &with_seqs/1)

    State.new(
      Keyword.merge(
        [session_id: "s1", model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")],
        opts
      )
    )
  end

  # A window small enough that a history a reader can count fills it, so the
  # compacting tests trip a real strategy rather than a stub. It rides on the
  # compactor because that is the only place a window is stated.
  #
  # `Pea.Compactor.Summary`'s mark is the window itself, 2_000 tokens here. The
  # id is one these tests can assert on travelling to the compact effect.
  defp compacting_state(opts) do
    state(
      Keyword.merge(
        [
          compactor: {Summary, context_window: @window},
          model: Pea.Model.new(Pea.API.LocalMessages, "pea-small")
        ],
        opts
      )
    )
  end

  # `count` exchanges, seqs 0 to 2N - 1, each reply measured at 1_000 tokens a
  # turn — so three exchanges are already past the mark and the question a test asks
  # is what the strategy is handed, not whether it is asked.
  defp long_history(count), do: history(count, &Usage.new(input: 1_000 * &1))

  # The same shape with no usage, for the one test that wants a history a strategy
  # could compact and would not: with no reading, these six exchanges are nothing.
  defp short_history(count), do: history(count, fn _index -> nil end)

  defp history(count, usage) do
    Enum.flat_map(1..count//1, fn index ->
      [
        user_entry(0, "ask #{index}"),
        assistant_entry(0,
          content: [Content.text("answer #{index}")],
          stop_reason: :stop,
          usage: usage.(index)
        )
      ]
    end)
    |> with_seqs()
  end

  # `count` exchanges and then a question with no answer yet: the log a call goes
  # out against, and so the log a provider's refusal comes back to.
  defp awaiting_reply(count) do
    entries = long_history(count)

    entries ++ [user_entry(count * 2, "and now?")]
  end

  # The other shape a refused history takes: an HTTP 400 the translator turned into a
  # failed generation, carrying the classification the provider stamped on it. No
  # provider code, because the core never reads one. The first shape is
  # `overflowed_message/0`, in the fixtures.
  defp refused(type) do
    error = Error.new(type, status: 400, message: "the request was refused")

    Message.assistant([], stop_reason: :error, error: error)
  end

  defp usage, do: Usage.new(input: 900, output: 30)

  # A generation that broke on the wire, with nothing delivered.
  defp failed_message do
    Message.assistant([],
      stop_reason: :error,
      error: Error.new(:transport, message: "socket closed")
    )
  end

  # A model that asked for two tools, neither answered yet: the shape `:resume` and
  # the tool-result inputs both read.
  defp batch_entries do
    calls = [
      Content.tool_call("c1", "read", %{"path" => "mix.exs"}),
      Content.tool_call("c2", "ls")
    ]

    [
      user_entry(0, "read it"),
      assistant_entry(1, stop_reason: :tool_use, content: calls)
    ]
  end
end
