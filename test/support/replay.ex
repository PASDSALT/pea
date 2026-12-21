defmodule Pea.Test.Replay do
  @moduledoc """
  Drives `Pea.Core.step/2` from a recorded session log.

  A session's entry log is the record of what happened to it. This module reads one
  back as the *inputs* that produced it and feeds them through the reducer, so a
  conversation that really occurred can be run again and compared against itself.
  That is 3.3's checkpoint: the effects come out as data, in order, and a test
  asserts the trace literally.

  ## Seqs make the comparison exact

  `Pea.Core` numbers entries from the leaf, so a replay that agrees with a log
  numbered from `0` agrees down to the seq.

  ## What the log cannot give back

  A log is not a recording of its inputs; it is a recording of their consequences,
  and two of those are one-way:

    * **An error entry standing on its own.** Every `"call_model"` error entry
      `Pea.Core` writes is written beside the failed generation that caused it, so one
      that does not follow a generation was not written by this core and there is no
      input that would produce it. Refused rather than guessed at. A `"compact"` error
      entry is the one exception: it is a whole input on its own, below.
    * **An interruption.** One `{:interrupted, _, _}` input writes several entries —
      the abandoned generation, the results answering its calls, the marker — and the
      first two are shaped exactly like a generation and a batch that arrived on their
      own. So the log holds no way to tell the one input from the three, and inverting
      it would produce a trace in which the turn continued. Refused too.

  A compaction is not one of them, which is worth saying because it looks like one:
  everything the *input* carried is in the entry. The message and the usage are what
  `c:Pea.Compactor.compact/3` returned.

  One field of the entry the replay writes comes from the replaying session rather than
  from the log, because it is the one `Pea.Core` stamps itself: `strategy` is
  whatever `:compactor` was passed to `run/2`. So a log compacted by one strategy
  replays under the name of the one replaying it, and comparing that field against the
  original compares the sessions rather than the reducer.

  ## The model is not in the log either

  `run/2` takes the same `:model`, `:system` and `:tools` a caller would pass
  `Pea.Core.State.new/1`, because none of them are recorded — the finding 3.2
  wrote down. A replay that omits `:model` gets `default_model/0`, this module's own
  stand-in, since `Pea.Core.State.new/1` requires one and most replays are not about
  which model answered. A test asserting a `:call_model` effect's model has to supply
  it.

  `:compactor` is the same kind of omission with a louder consequence: replaying a log
  that compacted *without* it replays the inputs faithfully and then keeps calling the
  model where the original session would have compacted again. A log holding a
  compaction is a log that had a strategy, and a replay of one wants it back.

  ## The trace is what catches a bad derivation

  `inputs/1` is the log-to-inputs inverse, and a wrong one is not caught by
  comparing entries. Splitting one two-result batch into two single-result inputs
  produces *byte-identical entries* — same order, same seqs — and a
  different effect trace, because the first of the two now sees an unanswered call
  and asks for it again. So the entry comparison and the trace assertion are two
  checks rather than one said twice, and the trace is the one that reads on this.
  """

  alias Pea.Core
  alias Pea.Core.{Effect, State}
  alias Pea.Message
  alias Pea.Session.{Context, Entry}

  @typedoc "An effect from the trace, with what a bare one reads off the state filled in."
  @type effect ::
          Effect.emit()
          | {:call_model, Context.t(), Pea.Model.t()}
          | Effect.run_tools()
          | {:compact, [Entry.t()]}
          | Effect.halt()

  # A model for the replays that are not about one. Pea has no configured default,
  # so the stand-in lives with the module that needs it rather than in the library.
  @default_model Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")

  @doc """
  The model a replay uses when the caller names none.

  ## Examples

      iex> Pea.Test.Replay.default_model().id
      "qwen3-8b"
  """
  @spec default_model() :: Pea.Model.t()
  def default_model, do: @default_model

  @doc """
  The inputs that produced `entries`, a log in root-to-leaf order.

  Entries a step *emits* are not inputs and are skipped: an error entry following a
  failed generation is a consequence of that generation. A run of consecutive
  tool-result entries is one `{:tool_results, _}` input, because that is what a
  batch coming back at once looks like in a log.

  Raises on an entry the log cannot explain — see the module note on the three
  one-way cases.

  ## Examples

      iex> entries = [
      ...>   Pea.Test.EntryFixtures.user_entry(0, "hi"),
      ...>   Pea.Test.EntryFixtures.assistant_entry(1)
      ...> ]
      iex> Pea.Test.Replay.inputs(entries) |> Enum.map(&elem(&1, 0))
      [:user_message, :model_result]
  """
  @spec inputs([Entry.t()]) :: [Core.input()]
  def inputs(entries) when is_list(entries), do: walk(entries)

  @doc """
  Replays `entries` through `Pea.Core.step/2` and returns the whole trace.

  `{effects, state}`, where `effects` is every effect every step produced,
  concatenated in order, and `state` is what the last step returned — so
  `Pea.Core.State.entries/1` is the log the replay built and can be compared with
  the one it was given.

  `opts` go to `Pea.Core.State.new/1`. `:session_id` defaults to the first
  entry's.

  ## Examples

      iex> entries = [Pea.Test.EntryFixtures.user_entry(0, "hi")]
      iex> {[{:emit, [entry]}, {:call_model, _context, _model}], _state} =
      ...>   Pea.Test.Replay.run(entries)
      iex> entry == hd(entries)
      true
  """
  @spec run([Entry.t()], keyword()) :: {[effect()], State.t()}
  def run(entries, opts \\ []) do
    opts
    |> Keyword.put_new_lazy(:session_id, fn -> hd(entries).session_id end)
    |> run_inputs(inputs(entries))
  end

  @doc """
  Steps `inputs` through `Pea.Core.step/2` from a state built with `opts`.

  `run/2` without the log: the same trace, for inputs that were generated rather
  than derived from one. `:model` falls back to `default_model/0`.

  ## Examples

      iex> {effects, _state} =
      ...>   Pea.Test.Replay.run_inputs(
      ...>     [session_id: "s1"],
      ...>     [{:user_message, Pea.Message.user("hi")}]
      ...>   )
      iex> Enum.map(effects, &elem(&1, 0))
      [:emit, :call_model]
  """
  @spec run_inputs(keyword(), [Core.input()]) :: {[effect()], State.t()}
  def run_inputs(opts, inputs) when is_list(opts) and is_list(inputs) do
    state = opts |> Keyword.put_new(:model, @default_model) |> State.new()

    {effects, state} =
      Enum.map_reduce(inputs, state, fn input, state ->
        {effects, state} = Core.step(state, input)

        {Enum.map(effects, &resolve(&1, state)), state}
      end)

    {Enum.concat(effects), state}
  end

  # The trace carries what the interpreter would read off the state for a bare effect:
  # the context and model a call goes out with, the entries a compaction is handed.
  defp resolve(:call_model, state), do: {:call_model, State.context(state), State.model(state)}
  defp resolve(:compact, state), do: {:compact, State.context(state).entries}
  defp resolve(effect, _state), do: effect

  # The entries already walked travel along, newest first, because one input cannot be
  # read from its entry alone: a compaction's plan is checked against the history it
  # was planned over. Everything else ignores them.
  defp walk(entries), do: walk(entries, [])

  defp walk([], _seen), do: []

  defp walk([%Entry.UserMessage{} = entry | rest], seen) do
    [{:user_message, Entry.message(entry)} | walk(rest, [entry | seen])]
  end

  defp walk([%Entry.Notification{} = entry | rest], seen) do
    [{:notification, entry.source, entry.content} | walk(rest, [entry | seen])]
  end

  # An overflowed generation followed by the compaction that failed on it is two
  # inputs, and the phase is what tells it from the pair below: matched first, so the
  # pair clause never reads a compact-phase error as the generation's consequence.
  defp walk(
         [%Entry.AssistantMessage{} = entry | [%Entry.Error{phase: "compact"} | _] = rest],
         seen
       ) do
    [{:model_result, Entry.message(entry)} | walk(rest, [entry | seen])]
  end

  # A failed generation and the error entry the core wrote beside it are one input,
  # and the pair is what says so: the core emits them adjacent, so an error entry is
  # a generation's consequence exactly when the generation is right there.
  defp walk([%Entry.AssistantMessage{} = entry, %Entry.Error{} = error | rest], seen) do
    if failed_generation?(entry) do
      [{:model_result, Entry.message(entry)} | walk(rest, [error, entry | seen])]
    else
      refuse(error)
    end
  end

  defp walk([%Entry.AssistantMessage{} = entry | rest], seen) do
    [{:model_result, Entry.message(entry)} | walk(rest, [entry | seen])]
  end

  defp walk([%Entry.ToolResult{} | _rest] = entries, seen) do
    {batch, rest} = Enum.split_while(entries, &match?(%Entry.ToolResult{}, &1))

    Enum.each(batch, &check_replayable/1)

    [
      {:tool_results, Enum.map(batch, &Entry.message/1)}
      | walk(rest, Enum.reverse(batch) ++ seen)
    ]
  end

  # A compaction that failed is one input, read from the error entry alone: what
  # the strategy handed back is the error, and the entry holds it whole.
  defp walk([%Entry.Error{phase: "compact"} = entry | rest], seen) do
    [{:compaction, {:error, entry.error}} | walk(rest, [entry | seen])]
  end

  defp walk([%Entry.Error{} = entry | _rest], _seen), do: refuse(entry)

  defp walk([%Entry.Interruption{} = entry | _rest], _seen), do: refuse(entry)

  defp walk([%Entry.Compaction{} = entry | rest], seen) do
    [{:compaction, {:ok, entry.summary, entry.usage}} | walk(rest, [entry | seen])]
  end

  @spec refuse(Entry.Error.t() | Entry.Interruption.t()) :: no_return()
  defp refuse(%Entry.Error{} = entry) do
    raise ArgumentError, """
    cannot tell what produced the error entry at seq #{entry.seq}.

    Every error entry Pea.Core writes with phase #{inspect(entry.phase)} is written \
    beside the failed generation that caused it, and this one does not follow a \
    generation — so there is no input that would produce it, and replaying it would \
    have to guess.
    """
  end

  defp refuse(%Entry.Interruption{} = entry) do
    raise ArgumentError, """
    the interruption at seq #{entry.seq} cannot be replayed.

    One {:interrupted, message, results} input writes the abandoned generation, the \
    results that answer its calls, and this marker — and the entries above it are \
    indistinguishable from a generation and a batch that arrived on their own. So \
    walk/2 would read one input back as three, and the trace would be a turn that \
    continued where the user stopped it.
    """
  end

  # `Pea.Message.failed?/1` plus `:pending`, and the extra member is not an
  # oversight. That predicate answers "should this be sent to a model", where a
  # `:pending` message is a hand-assembled prefill and must survive. This one
  # answers "did `Pea.Core` write an error entry beside this", and its `:pending`
  # clause is defensive for the same reason the core's is — so a log holding that
  # pair is one this module can still invert rather than refuse.
  defp failed_generation?(%Entry.AssistantMessage{message: message}) do
    Message.failed?(message) or message.stop_reason == :pending
  end

  defp check_replayable(%Entry.ToolResult{}), do: :ok
end
