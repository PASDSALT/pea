defmodule Pea.Test.EntryFixtures do
  @moduledoc """
  Entries with their seqs spelled out, for tests that assert on a log.

  Every builder takes its `seq` first. A test that asserts an effect trace writes
  `0`, `1`, `2`.

  The session is always `"s1"`. `Pea.Session.context/2` refuses a log spanning
  more than one session, so a fixture that varied it would only ever be used to test
  that refusal — and that test wants to build the mismatch explicitly anyway.
  """

  alias Pea.Session.Entry
  alias Pea.{Content, Error, Message, Session, Usage}

  @session_id "s1"

  @doc "The session id every fixture entry belongs to."
  @spec session_id() :: String.t()
  def session_id, do: @session_id

  @doc """
  A log of `count` user messages, seqs `0` up.

  The shape `Pea.Session.context/2` requires and `Pea.Core.State.new/1` checks.
  """
  @spec log(non_neg_integer()) :: [Entry.UserMessage.t()]
  def log(count) do
    Enum.map(0..(count - 1)//1, &user_entry/1)
  end

  @doc """
  `entries` with each one's `seq` set to its index.

  For a list built kind by kind rather than in order.
  """
  @spec with_seqs([Entry.t()]) :: [Entry.t()]
  def with_seqs(entries) do
    entries |> Enum.with_index() |> Enum.map(fn {entry, seq} -> %{entry | seq: seq} end)
  end

  @doc """
  `count` exchanges of a user message and an assistant reply, seqs `0` up.

  User messages say `"ask 1"` up, and `:from` starts the numbering higher — for a
  test that appends a second run to a first. `with_seqs/1` renumbers a composed
  list.
  """
  @spec exchanges(non_neg_integer(), keyword()) :: [Entry.t()]
  def exchanges(count, opts \\ []) do
    from = Keyword.get(opts, :from, 1)

    from..(from + count - 1)//1
    |> Enum.flat_map(fn index -> [user_entry(0, "ask #{index}"), assistant_entry(0)] end)
    |> with_seqs()
  end

  @doc """
  One exchange that took a tool round trip: four entries where an ordinary one is two.

  An assistant message carrying a call, the result answering it, and the reply
  that followed. Seqs are `0` to `3`.
  """
  @spec tool_exchange() :: [Entry.t()]
  def tool_exchange do
    [
      user_entry(0, "ask 1"),
      assistant_entry(1, content: [Content.tool_call("call1", "read", %{})]),
      tool_result_entry(2, "call1", "read"),
      assistant_entry(3)
    ]
  end

  @doc """
  A context of no entries, the smallest thing `c:Pea.Compactor.should_compact?/3`
  accepts.

  For a test about a threshold that wants a history of no size at all.
  """
  @spec empty() :: Session.Context.t()
  def empty, do: Session.context([], session_id: @session_id)

  @doc """
  A context whose `Pea.Compactor.Budget.for_turn/2` reading is exactly `tokens`.

  One exchange whose reply carries `tokens` of input usage. A test about a
  threshold names the count it wants to stand at, with no other arithmetic to
  assert on the way.
  """
  @spec standing_at(non_neg_integer()) :: Session.Context.t()
  def standing_at(0), do: empty()

  def standing_at(tokens) when is_integer(tokens) and tokens > 0 do
    reply = assistant_entry(1, stop_reason: :stop, usage: Usage.new(input: tokens))

    Session.context([user_entry(0, "ask 1"), reply], session_id: @session_id)
  end

  @doc "A compaction entry that replaces every entry before it."
  @spec compaction_entry(Entry.seq(), String.t()) :: Entry.Compaction.t()
  def compaction_entry(seq, summary \\ "summarised") do
    Entry.compaction(seq: seq, session_id: @session_id, summary: summary, strategy: "summary")
  end

  @doc "A user-message entry."
  @spec user_entry(Entry.seq(), String.t()) :: Entry.UserMessage.t()
  def user_entry(seq, text \\ "hi") do
    Entry.user_message(seq: seq, session_id: @session_id, message: Message.user(text))
  end

  @doc """
  An assistant-message entry.

  `opts` are the message's — `:content` names its blocks, the rest go to
  `Pea.Message.assistant/2`.
  """
  @spec assistant_entry(Entry.seq(), keyword()) :: Entry.AssistantMessage.t()
  def assistant_entry(seq, opts \\ [stop_reason: :stop]) do
    {content, opts} = Keyword.pop(opts, :content, [Content.text("ok")])

    Entry.assistant_message(
      seq: seq,
      session_id: @session_id,
      message: Message.assistant(content, opts)
    )
  end

  @doc """
  The assistant message a provider that refused the history sends.

  A `:context_overflow` stop — the compactor's reactive trigger — carrying the wire
  string Bedrock's translator read it from. Here rather than in each test because
  the spelling belongs to the translator, and a test file that repeats it is a
  second place.
  """
  @spec overflowed_message() :: Message.Assistant.t()
  def overflowed_message do
    Message.assistant([],
      stop_reason: :context_overflow,
      raw_stop_reason: "MODEL_CONTEXT_WINDOW_EXCEEDED"
    )
  end

  @doc "`overflowed_message/0` as an entry, for a log a session resumes from."
  @spec overflowed_entry(Entry.seq()) :: Entry.AssistantMessage.t()
  def overflowed_entry(seq) do
    Entry.assistant_message(seq: seq, session_id: @session_id, message: overflowed_message())
  end

  @doc """
  A tool-result entry answering `call_id`.

  `opts` go to `Pea.Session.Entry.tool_result/1`.
  """
  @spec tool_result_entry(Entry.seq(), String.t(), String.t(), String.t(), keyword()) ::
          Entry.ToolResult.t()
  def tool_result_entry(seq, call_id, name, content \\ "done", opts \\ []) do
    Entry.tool_result(
      [
        seq: seq,
        session_id: @session_id,
        tool_call_id: call_id,
        name: name,
        content: content
      ] ++ opts
    )
  end

  @doc "An error entry, in the `\"call_model\"` phase unless another is named."
  @spec error_entry(Entry.seq(), Error.t(), String.t()) :: Entry.Error.t()
  def error_entry(
        seq,
        error \\ Error.new(:transport, message: "socket closed"),
        phase \\ "call_model"
      ) do
    Entry.error(seq: seq, session_id: @session_id, error: error, phase: phase)
  end
end
