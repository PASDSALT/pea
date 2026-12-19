# The session log and context

This page explains how Pea represents conversation history: why every session is
backed by an append-only log of entries, and how `Pea.Session` projects that log
into the message context sent to a model on each turn. It is written for
developers who want to understand how Pea persists, compacts, and resumes
conversations.

## Two views of the same conversation

An LLM agent session serves two audiences with incompatible requirements:

- **Humans, tools, and persistence backends** need a complete, faithful audit
  trail of everything that happened—including failed model calls, user
  interruptions, background notifications, raw tool calls, and the original
  messages that were later summarized.
- **The language model** needs a clean, valid sequence of alternating messages
  that fits inside its context window, contains no dangling tool calls or half-streamed
  failures, and reflects any compactions that have shortened earlier turns.

Many agent frameworks keep a single mutable list of API messages in memory and
mutate it in place when compacting, retrying, or recovering from errors. Once
the in-memory list is overwritten, the original turns are gone unless a separate
logging layer recorded them. Furthermore, if a process crashes mid-turn, a
mutated message list can be left in a state that provider APIs reject—such as an
assistant tool call with no matching tool result.

Pea separates these two concerns into distinct data structures:

1. **The session log** — an immutable, append-only sequence of
   `t:Pea.Session.Entry.t/0` structs stored via `Pea.Storage`.
2. **The session context** — a `Pea.Session.Context` struct built on demand by
   `Pea.Session.context/2` and rendered into a `Pea.API.Context` by
   `Pea.Session.to_api_context/2`.

The log is the single source of truth; the context is a pure projection of the
log.

## Append-only entries and sequence numbers

Every event that changes the state of a conversation is recorded as a
`Pea.Session.Entry` struct identified by `{session_id, seq}`, where `seq` is a
contiguous zero-based integer (`0, 1, 2, ...`). `Pea.Session.Log` enforces that a
session's entries start at `0` and contain no gaps or duplicate sequence
numbers, and `Pea.Storage` rejects any append whose `{session_id, seq}` key is
already taken.

Because entries are never mutated or deleted in normal operation, appending is
the only write operation a session performs during a turn. The seven entry types
capture both conversational messages and lifecycle facts:

- `Pea.Session.Entry.UserMessage` and `Pea.Session.Entry.AssistantMessage` hold
  the `Pea.Message` structs exchanged with the model.
- `Pea.Session.Entry.ToolResult` records the outcome of each tool call. The
  call itself is a `Pea.Content.ToolCall` block in the `AssistantMessage`.
- `Pea.Session.Entry.Notification` records out-of-band messages from background
  tasks or the host application, preserving the sender's `source` and timestamp.
- `Pea.Session.Entry.Compaction` records which earlier `seq`s were compacted,
  which strategy ran, the replacement summary (if any), and the token usage of
  the summarizing call.
- `Pea.Session.Entry.Error` and `Pea.Session.Entry.Interruption` record why a
  turn failed or was aborted.

To see whether a session has unfinished tool work,
`Pea.Core.State.outstanding_tool_calls/1` scans the log's `AssistantMessage`
entries for tool calls that do not yet have a matching `ToolResult` with the
same `tool_call_id`.

## Projecting the log into a context

Before each model call, `Pea.Session.context/2` transforms the full list of
entries into the active `Pea.Session.Context`. This projection happens in two
passes: applying compactions and dropping unsendable entries.

### Non-destructive compaction

A `Pea.Compactor` strategy does not delete old entries from `Pea.Storage`.
`Pea.Core` appends a `Pea.Session.Entry.Compaction` entry whose `summary` field
holds the text that replaces the history.

`Pea.Session.context/2` starts the active context at the latest compaction. The
compaction renders as the first message, and the entries appended after it
follow. Each compaction replaces everything before it, an earlier compaction
included. The full history stays in `Pea.Storage` for inspection, debugging, or
offline evaluation.

### Filtering failed and log-only entries

Provider APIs impose strict structural invariants on message histories: every
assistant tool call must be followed by a matching tool result, and partial
messages from failed streams should not pollute subsequent turns. Rather than
cleaning up the stored log after a failure, `Pea.Session.context/2` filters
these out during projection:

- **Failed generations** — Any `Pea.Session.Entry.AssistantMessage` whose
  message has `stop_reason: :error` or `stop_reason: :context_overflow` is
  excluded (`Pea.Message.failed?/1`).
- **Orphaned tool results** — Any `Pea.Session.Entry.ToolResult` whose
  `tool_call_id` does not belong to a surviving, non-failed assistant message is
  dropped.
- **Audit-only entries** — `Pea.Session.Entry.Error` entries are omitted.

By contrast, an aborted assistant message (`stop_reason: :aborted`) *is* kept in
the context. When a user interrupts a turn, `Pea.Core` records the partial
assistant message, synthesizes error `ToolResult` entries for any unanswered
tool calls, and appends a `Pea.Session.Entry.Interruption`. Keeping those in the
context lets the model see what it was doing when the user steered or stopped
it.

## Rendering for continuation vs. summarization

Once `Pea.Session.context/2` has selected and ordered the surviving entries,
`Pea.Session.to_api_context/2` renders each entry into `Pea.Message` structs via
`Pea.Session.render_entry/2`.

Entries that are not native provider messages—such as `Compaction`,
`Interruption`, and `Notification`—are rendered as synthetic user messages
(for example, `[notification from task:t7qx2m]` or
`[the user interrupted the turn]`) so every provider can consume them without
special wire-protocol support.

`Pea.Session.to_api_context/2` also accepts a `t:Pea.Session.Context.target/0`
argument: `:continuation` (the default) or `:summarization`. The two targets
exist because a model continuing a tool loop and a model summarizing past turns
have different needs:

- Under `:continuation`, assistant messages keep their `Pea.Content.Thinking`
  and `Pea.Content.ToolCall` blocks intact, and `ToolResult` entries become
  `Pea.Message.ToolResult` messages so the provider's tool-use protocol works
  normally.
- Under `:summarization`, thinking blocks are stripped and tool calls and tool
  results are flattened into plain text markers (`[called tool read with ...]`
  and `[tool read returned]`). If `Pea.Compactor.Summary` sent raw `ToolCall`
  blocks to a summarizing model, the provider might either require tool
  declarations to be present or mistake the transcript for an active tool turn
  and emit new tool calls instead of a summary.

## Trade-offs

Projecting the context from the log on every turn trades a small amount of CPU
work (a linear scan over the session's entries) for strong invariants:

- **Crash recovery is free.** When a session process restarts, it reads its
  entries from `Pea.Storage` and rebuilds its state; there is no separate
  checkpoint format to keep in sync.
- **Compaction is reversible in inspection tools.** Because covered entries stay
  in storage, trace readers and `mix pea.session` can display both the full
  transcript and the exact context the model saw at any point.
- **Provider independence.** `Pea.Session.Codec` serializes entries once in a
  provider-neutral JSON format; `Pea.Session.to_api_context/2` and each
  provider's translator can re-render the same stored log for a different model
  or provider on a later turn.

## Where to go next

- Read [Core and runtime](core-and-runtime.md) to see how `Pea.Core` and
  `Pea.Runtime.Server` drive the session log across turns.
- See [How to configure compaction](../howtos/how-to-configure-compaction.md) and
  [How to write a compaction strategy](../howtos/how-to-write-a-compaction-strategy.md)
  for practical guides on compacting session history.
- See [How to write a storage adapter](../howtos/how-to-write-a-storage-adapter.md) and
  [How to buffer storage writes](../howtos/how-to-buffer-storage-writes.md) to persist
  session logs.
- Consult `Pea.Session`, `Pea.Session.Entry`, `Pea.Session.Context`, and
  `Pea.Session.Codec` for API details.
