defmodule Pea.Core do
  @moduledoc """
  The functional core of the agent process.

  `step/2` takes a state and one input and returns the effects to carry out and
  the next state. `Pea.Core.Effect` lists the effects.

  `Pea.Runtime.Server` is the process that runs these effects and feeds their
  results back into `step/2`.

      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      state = Pea.Core.State.new(session_id: "s1", model: model)

      {[{:emit, _entries}, :call_model], state} =
        Pea.Core.step(state, {:user_message, Pea.Message.user("hi")})

      context = Pea.Core.State.context(state)
      {:ok, message} = Pea.API.collect(Pea.Session.to_api_context(context), model)

      {effects, _state} = Pea.Core.step(state, {:model_result, message})
      # [{:emit, [entry]}, {:halt, :stop}]         the turn ended
      # [{:emit, entries}, {:run_tools, calls}]    the model returned tool calls
  """

  alias Pea.Compactor
  alias Pea.Core.{Effect, State}
  alias Pea.Error
  alias Pea.Message
  alias Pea.Session.Entry
  alias Pea.Usage

  # phase tags for errors
  @call_model_phase "call_model"
  @compact_phase "compact"

  @typedoc """
  The inputs `step/2` takes.

    * `{:user_message, message}` - new message from the user.
    * `{:notification, source, content}` - new message from an automated source.
    * `{:queued, inputs}` - user messages and notifications that arrived during a
      turn, oldest first. Each is appended, then one call is planned.
    * `{:model_result, message}` - model call finished.
    * `{:tool_results, results}` - a batch of tool calls finished.
    * `{:compaction, result}` - a compaction finished or was skipped.
    * `{:interrupted, message, results}` - turn was interrupted, with any partial
      assistant message and completed tool results.
    * `:resume` - continue an incomplete turn from the session log.
  """
  @type input ::
          {:user_message, Message.User.t()}
          | {:notification, String.t(), [Pea.Content.t()]}
          | {:queued,
             [{:user_message, Message.User.t()} | {:notification, String.t(), [Pea.Content.t()]}]}
          | {:model_result, Message.Assistant.t()}
          | {:tool_results, [Message.ToolResult.t()]}
          | {:compaction, {:ok, String.t(), Usage.t() | nil} | :noop | {:error, Error.t()}}
          | {:interrupted, Message.Assistant.t() | nil, [Message.ToolResult.t()]}
          | :resume

  @doc """
  Advances the agent loop by one input.

  Returns `{effects, state}`.

  ## Examples

  User message:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> {[{:emit, [entry]}, :call_model], state} =
      ...>   Pea.Core.step(state, {:user_message, Pea.Message.user("hi")})
      iex> context = Pea.Core.State.context(state)
      iex> {entry.seq, Enum.count(context.entries), Pea.Core.State.model(state).id}
      {0, 1, "qwen3-8b"}

  Notification:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> {[{:emit, [entry]}, :call_model], state} =
      ...>   Pea.Core.step(state, {:notification, "ci", [Pea.Content.text("build finished")]})
      iex> {entry.type, entry.source, Enum.count(Pea.Core.State.context(state).entries)}
      {:notification, "ci", 1}

  Queued messages:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> queued = [
      ...>   {:user_message, Pea.Message.user("also check the tests")},
      ...>   {:notification, "ci", [Pea.Content.text("build finished")]}
      ...> ]
      iex> {[{:emit, [first]}, {:emit, [second]}, :call_model], _state} =
      ...>   Pea.Core.step(state, {:queued, queued})
      iex> {first.seq, second.seq, second.type}
      {0, 1, :notification}

  Model result:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> message = Pea.Message.assistant([Pea.Content.text("hello")], stop_reason: :stop)
      iex> {[{:emit, [entry]}, halt], _state} = Pea.Core.step(state, {:model_result, message})
      iex> {entry.type, halt}
      {:assistant_message, {:halt, :stop}}

  Model result with tool calls:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> calls = [Pea.Content.tool_call("c1", "read", %{}), Pea.Content.tool_call("c2", "ls", %{})]
      iex> message = Pea.Message.assistant(calls, stop_reason: :tool_use)
      iex> {[{:emit, [assistant]}, {:run_tools, ran}], _state} =
      ...>   Pea.Core.step(state, {:model_result, message})
      iex> {assistant.type, Enum.map(ran, & &1.id)}
      {:assistant_message, ["c1", "c2"]}

  Interruption:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> state = Pea.Core.State.new(session_id: "s1", model: model)
      iex> partial = Pea.Message.assistant([Pea.Content.text("Reading ")], stop_reason: :aborted)
      iex> {[{:emit, entries}, halt], _state} =
      ...>   Pea.Core.step(state, {:interrupted, partial, []})
      iex> {Enum.map(entries, & &1.type), halt}
      {[:assistant_message, :interruption], {:halt, :aborted}}

  Resuming a completed turn is a no-op:

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> {effects, _state} = Pea.Core.step(Pea.Core.State.new(session_id: "s1", model: model), :resume)
      iex> effects
      []
  """
  @spec step(State.t(), input()) :: {[Effect.t()], State.t()}
  def step(state, input)

  def step(state, {:user_message, %Message.User{}} = input), do: start_turn(state, [input])

  def step(state, {:notification, source, content} = input)
      when is_binary(source) and is_list(content) do
    start_turn(state, [input])
  end

  def step(state, {:queued, [_ | _] = inputs}), do: start_turn(state, inputs)

  def step(state, {:model_result, %Message.Assistant{} = message}) do
    model_result(state, message)
  end

  def step(state, {:tool_results, results}) when is_list(results) do
    tool_results(state, results)
  end

  def step(state, {:compaction, result}), do: compacted(state, result)

  def step(state, {:interrupted, message, results}) when is_list(results) do
    interrupted(state, message, results)
  end

  def step(state, :resume), do: continue(state)

  # One `:emit` per input, then one plan against the log with all of them in it.
  defp start_turn(state, inputs) do
    {entries, state} = Enum.map_reduce(inputs, state, &append_input/2)
    {call, state} = call_model(state)

    {Enum.map(entries, &{:emit, [&1]}) ++ [call], state}
  end

  defp append_input({:user_message, %Message.User{} = message}, state),
    do: append_log_entry(state, &Entry.user_message/1, message: message)

  defp append_input({:notification, source, content}, state)
       when is_binary(source) and is_list(content),
       do: append_log_entry(state, &Entry.notification/1, source: source, content: content)

  defp model_result(state, %Message.Assistant{stop_reason: :tool_use} = message) do
    case State.executable_tool_calls(message) do
      [] ->
        failed(state, message, protocol_error("the model asked to use tools but named none"))

      calls ->
        {entries, state} = append_generation(state, message)

        {[{:emit, entries}, {:run_tools, calls}], state}
    end
  end

  defp model_result(state, %Message.Assistant{stop_reason: :error} = message) do
    failed(
      state,
      message,
      message.error || protocol_error("the provider reported a failure with no error attached")
    )
  end

  defp model_result(state, %Message.Assistant{stop_reason: :pending} = message) do
    failed(state, message, protocol_error("the stream ended without a stop reason"))
  end

  defp model_result(state, %Message.Assistant{stop_reason: :context_overflow} = message) do
    {entry, state} = append_log_entry(state, &Entry.assistant_message/1, message: message)

    {[{:emit, [entry]}, reactive_compaction(state) || {:halt, :context_overflow}], state}
  end

  defp model_result(state, %Message.Assistant{stop_reason: reason} = message) do
    {entry, state} = append_log_entry(state, &Entry.assistant_message/1, message: message)

    {[{:emit, [entry]}, {:halt, reason}], state}
  end

  defp tool_results(state, []), do: {[], state}

  defp tool_results(state, results) do
    {entries, state} = Enum.map_reduce(results, state, &append_tool_result/2)
    {effects, state} = continue(state)

    {[{:emit, entries} | effects], state}
  end

  # Upon interruption entries are written to the session log in the following order:
  #
  # 1. The aborted assistant message.
  # 2. The tool results that happened to finish during the cancel.
  # 3. A synthesized "cancelled" tool result for every call that never got a real answer.
  # 4. A final Interruption entry.
  defp interrupted(state, message, results) do
    {abandoned, state} = append_abandoned(state, message)
    {answers, state} = Enum.map_reduce(results, state, &append_tool_result/2)

    {unanswered, state} =
      Enum.map_reduce(State.cancellable_tool_calls(state), state, &append_cancelled/2)

    {entry, state} = append_log_entry(state, &Entry.interruption/1, [])

    {[{:emit, abandoned ++ answers ++ unanswered ++ [entry]}, {:halt, :aborted}], state}
  end

  defp append_tool_result(%Message.ToolResult{} = result, state) do
    append_log_entry(state, &Entry.tool_result/1,
      tool_call_id: result.tool_call_id,
      name: result.tool_name,
      content: result.content,
      error?: result.error?
    )
  end

  defp append_abandoned(state, nil), do: {[], state}

  defp append_abandoned(state, %Message.Assistant{} = message),
    do: append_generation(state, message)

  defp append_generation(state, %Message.Assistant{} = message) do
    {assistant, state} = append_log_entry(state, &Entry.assistant_message/1, message: message)

    {[assistant], state}
  end

  # match how `Pea.Tool.Runner` describes errors
  # `"<tool>: <what happened>"`
  defp append_cancelled(call, state) do
    append_log_entry(state, &Entry.tool_result/1,
      tool_call_id: call.id,
      name: call.name,
      content: "#{call.name}: the user interrupted the turn before this call answered",
      error?: true
    )
  end

  defp continue(state) do
    case State.outstanding_tool_calls(state) do
      [] -> resume_call(state, State.leaf(state))
      calls -> {[{:run_tools, calls}], state}
    end
  end

  defp compacted(state, {:ok, msg, usage}) do
    {entry, state} =
      append_log_entry(state, &Entry.compaction/1,
        strategy: state |> State.compactor() |> Compactor.name(),
        summary: msg,
        usage: usage
      )

    {effects, state} = continue(state)

    {[{:emit, [entry]} | effects], state}
  end

  # On `:noop`, continue with what triggered the compaction: halt after an overflow,
  # or call the model before one.
  defp compacted(state, :noop) do
    case State.leaf(state) do
      %Entry.AssistantMessage{} ->
        {[{:halt, :context_overflow}], state}

      %Entry.Error{error: %Error{type: :context_overflow} = error} ->
        {[{:halt, {:error, error}}], state}

      _leaf ->
        {[:call_model], state}
    end
  end

  # After an overflow the call cannot be made, so a failure ends the turn. Before a
  # call the context is still under the window, so the failure is recorded and the
  # call goes out. `preflight_compaction/2` does not ask again this turn.
  defp compacted(state, {:error, %Error{} = error}) do
    overflowed? = overflowed?(State.leaf(state))
    {entry, state} = append_error(state, error, @compact_phase)

    if overflowed? do
      {[{:emit, [entry]}, {:halt, {:error, error}}], state}
    else
      {[{:emit, [entry]}, :call_model], state}
    end
  end

  defp overflowed?(%Entry.AssistantMessage{message: %{stop_reason: :context_overflow}}), do: true
  defp overflowed?(%Entry.Error{error: %Error{type: :context_overflow}}), do: true
  defp overflowed?(_leaf), do: false

  defp resume_call(state, nil), do: {[], state}

  defp resume_call(state, %Entry.AssistantMessage{message: %{stop_reason: :context_overflow}}),
    do: {List.wrap(reactive_compaction(state)), state}

  defp resume_call(state, %Entry.Error{error: %Error{type: :context_overflow}}) do
    case reactive_compaction(state) do
      nil -> next_call(state)
      compact -> {[compact], state}
    end
  end

  defp resume_call(state, %Entry.AssistantMessage{}), do: {[], state}
  defp resume_call(state, %Entry.Interruption{}), do: {[], state}
  defp resume_call(state, %Entry.UserMessage{}), do: next_call(state)
  defp resume_call(state, %Entry.Notification{}), do: next_call(state)
  defp resume_call(state, %Entry.ToolResult{}), do: next_call(state)
  defp resume_call(state, %Entry.Compaction{}), do: next_call(state)
  defp resume_call(state, %Entry.Error{}), do: next_call(state)

  defp next_call(state) do
    {call, state} = call_model(state)

    {[call], state}
  end

  defp call_model(state) do
    context = State.context(state)

    {preflight_compaction(state, context) || :call_model, state}
  end

  defp failed(state, message, error) do
    {assistant, state} = append_log_entry(state, &Entry.assistant_message/1, message: message)
    {entry, state} = append_error(state, error, @call_model_phase)

    {[{:emit, [assistant, entry]}, overflow_compaction(state, error) || {:halt, {:error, error}}],
     state}
  end

  defp overflow_compaction(state, %Error{type: :context_overflow}) do
    reactive_compaction(state)
  end

  defp overflow_compaction(_state, %Error{}), do: nil

  defp preflight_compaction(state, context) do
    if State.should_compact?(state, context) and not compaction_failed_this_turn?(state),
      do: :compact
  end

  # Back to the input that started the turn.
  defp compaction_failed_this_turn?(state) do
    state
    |> State.entries()
    |> Enum.reverse()
    |> Enum.reduce_while(false, fn
      %Entry.Error{phase: @compact_phase}, _acc -> {:halt, true}
      %Entry.UserMessage{}, _acc -> {:halt, false}
      %Entry.Notification{}, _acc -> {:halt, false}
      _entry, acc -> {:cont, acc}
    end)
  end

  defp reactive_compaction(state) do
    if State.compactor(state), do: :compact
  end

  defp append_error(state, error, phase) when is_binary(phase) do
    append_log_entry(state, &Entry.error/1, error: error, phase: phase)
  end

  defp protocol_error(message), do: Error.new(:protocol, message: message)

  defp append_log_entry(state, builder, opts) do
    entry =
      builder.(
        opts ++
          [
            seq: seq(state),
            session_id: State.session_id(state)
          ]
      )

    {entry, State.append(state, entry)}
  end

  defp seq(state) do
    case State.leaf(state) do
      nil -> 0
      leaf -> leaf.seq + 1
    end
  end
end
