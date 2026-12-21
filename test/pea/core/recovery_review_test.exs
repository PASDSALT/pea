defmodule Pea.Core.RecoveryReviewTest do
  use ExUnit.Case, async: true

  alias Pea.Compactor.Summary
  alias Pea.Core.State
  alias Pea.Session.Entry
  alias Pea.Test.Replay
  alias Pea.{Content, Core, Error, Message, Model, Session}

  describe "tool calls from a failed generation" do
    test "resume retries the model rather than executing the failed generation's calls" do
      state = failed_tool_turn()
      restored = state(entries: State.entries(state))

      assert {[:call_model], _state} = Core.step(restored, :resume)
    end

    test "answering a later successful batch does not resurrect a failed call" do
      state = failed_tool_turn()
      call = Content.tool_call("accepted", "read", %{"path" => "mix.exs"})

      {[{:emit, [_user]}, :call_model], state} =
        Core.step(state, {:user_message, Message.user("try again")})

      {[{:emit, [_assistant]}, {:run_tools, [^call]}], state} =
        Core.step(state, {:model_result, Message.assistant([call], stop_reason: :tool_use)})

      result = Message.tool_result(call.id, call.name, "file contents")

      assert {[{:emit, [_result]}, :call_model], _state} =
               Core.step(state, {:tool_results, [result]})
    end

    test "the failed generation is retained for audit but absent from model context" do
      state = failed_tool_turn()

      assert [%Entry.UserMessage{}, %Entry.AssistantMessage{}, %Entry.Error{}] =
               State.entries(state)

      assert [%Message.User{}] =
               state |> State.context() |> Session.to_api_context() |> Map.fetch!(:messages)
    end
  end

  describe "execution eligibility across live execution and recovery" do
    for reason <- [:pending, :max_tokens, :stop, :refusal, :aborted, :error, :context_overflow] do
      test "#{reason} calls never execute live, on replay, or after restart" do
        reason = unquote(reason)
        call = Content.tool_call("unapproved", "bash", %{"command" => "echo side-effect"})
        message = Message.assistant([Content.text("partial"), call], stop_reason: reason)
        {_, initial} = Core.step(state(), {:user_message, Message.user("hi")})
        {effects, live} = Core.step(initial, {:model_result, message})
        refute Enum.any?(effects, &match?({:run_tools, _}, &1))

        entries = State.entries(live)
        assert %Entry.AssistantMessage{message: ^message} = Enum.at(entries, 1)
        restored = state(entries: entries)
        expected = if reason in [:pending, :error], do: [:call_model], else: []
        assert {^expected, ^restored} = Core.step(restored, :resume)

        # Recovery from the assistant entry alone must also be safe.
        prefix = state(entries: Enum.take(entries, 2))
        assert {[], ^prefix} = Core.step(prefix, :resume)

        {replayed_effects, replayed} = Replay.run(entries)
        refute Enum.any?(replayed_effects, &match?({:run_tools, _}, &1))
        assert State.entries(replayed) == entries
        assert {^expected, _} = Core.step(replayed, :resume)

        context = State.context(restored).entries

        if reason in [:error, :context_overflow] do
          refute Enum.any?(context, &match?(%Entry.AssistantMessage{}, &1))
        else
          assert Enum.any?(context, &match?(%Entry.AssistantMessage{message: ^message}, &1))
        end

        # A later approved batch must not resurrect the old call when it completes.
        {_, next} = Core.step(restored, {:user_message, Message.user("try again")})
        approved = Content.tool_call("approved", "read", %{})

        assert {[{:emit, _}, {:run_tools, [^approved]}], next} =
                 Core.step(
                   next,
                   {:model_result, Message.assistant([approved], stop_reason: :tool_use)}
                 )

        assert {[{:emit, _}, :call_model], _} =
                 Core.step(next, {:tool_results, [Message.tool_result("approved", "read", "ok")]})
      end
    end
  end

  describe "interruption cleanup is independent of execution eligibility" do
    for reason <- [
          :pending,
          :max_tokens,
          :stop,
          :refusal,
          :aborted,
          :tool_use,
          :error,
          :context_overflow
        ] do
      test "#{reason} partial calls preserve cancellation and context behavior" do
        reason = unquote(reason)
        calls = [Content.tool_call("answered", "read"), Content.tool_call("partial", "bash")]
        message = Message.assistant(calls, stop_reason: reason)
        result = Message.tool_result("answered", "read", "real answer")

        assert {[{:emit, entries}, {:halt, :aborted}], live} =
                 Core.step(state(), {:interrupted, message, [result]})

        assert %Entry.AssistantMessage{message: ^message} = hd(entries)
        assert %Entry.ToolResult{tool_call_id: "answered", error?: false} = Enum.at(entries, 1)
        assert %Entry.Interruption{} = List.last(entries)
        assert Session.Log.valid?(entries)

        if reason in [:error, :context_overflow] do
          assert length(entries) == 3
          assert [%Entry.Interruption{}] = State.context(live).entries
        else
          assert [_, _, %Entry.ToolResult{tool_call_id: "partial", error?: true}, _] = entries
          assert State.context(live).entries == entries
        end

        restored = state(entries: entries)
        assert {[], ^restored} = Core.step(restored, :resume)
        assert State.outstanding_tool_calls(restored) == []
        assert State.cancellable_tool_calls(restored) == []
      end
    end
  end

  describe "recovery while reactive compaction is pending" do
    test "an overflow stop resumes the compaction requested before the crash" do
      assert_pending_compaction_resumes(Message.assistant([], stop_reason: :context_overflow))
    end

    test "an overflow error resumes compaction even without a preflight threshold" do
      message =
        Message.assistant([],
          stop_reason: :error,
          error: Error.new(:context_overflow, message: "context window exceeded")
        )

      assert_pending_compaction_resumes(message)
    end

    test "a completed turn remains idle with the same compactor configuration" do
      state = state(compactor: Summary)
      {_effects, state} = Core.step(state, {:user_message, Message.user("hi")})

      {[{:emit, [_assistant]}, {:halt, :stop}], state} =
        Core.step(
          state,
          {:model_result, Message.assistant([Content.text("done")], stop_reason: :stop)}
        )

      restored = state(entries: State.entries(state), compactor: Summary)
      assert {[], ^restored} = Core.step(restored, :resume)
    end
  end

  defp assert_pending_compaction_resumes(message) do
    # No threshold: only the provider's overflow can trigger compaction here.
    state = state(compactor: Summary)
    {_effects, state} = Core.step(state, {:user_message, Message.user("first question")})

    {_effects, state} =
      Core.step(
        state,
        {:model_result, Message.assistant([Content.text("answer")], stop_reason: :stop)}
      )

    {_effects, state} = Core.step(state, {:user_message, Message.user("second question")})

    {_effects, state} =
      Core.step(
        state,
        {:model_result, Message.assistant([Content.text("answer")], stop_reason: :stop)}
      )

    {_effects, state} = Core.step(state, {:user_message, Message.user("third question")})
    {[{:emit, _entries}, :compact], state} = Core.step(state, {:model_result, message})

    # Crash after :emit, before the compaction task returns an entry.
    restored = state(entries: State.entries(state), compactor: Summary)
    assert {[:compact], _state} = Core.step(restored, :resume)
  end

  defp failed_tool_turn do
    {_effects, state} = Core.step(state(), {:user_message, Message.user("read mix.exs")})

    message =
      Message.assistant([Content.tool_call("failed", "read", %{"path" => "mix.exs"})],
        stop_reason: :error,
        error: Error.new(:transport, message: "stream disconnected after a tool block")
      )

    {[{:emit, _entries}, {:halt, {:error, _error}}], state} =
      Core.step(state, {:model_result, message})

    state
  end

  defp state(opts \\ []) do
    State.new(
      Keyword.merge([session_id: "s1", model: Model.new(Pea.API.LocalMessages, "test")], opts)
    )
  end
end
