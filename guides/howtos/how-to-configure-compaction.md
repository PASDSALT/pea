# How to configure compaction

This guide shows how to configure a session to compact its conversation history
when it approaches the model's context window, choose between the built-in
compaction strategies, and observe compactions in a subscriber. You need a
running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Enable compaction on a session

Pass a `t:Pea.Compactor.spec/0` tuple as `:compactor` to `Pea.start_session/1`
along with `:context_window`:

```elixir
{:ok, session} =
  Pea.start_session(
    compactor: {Pea.Compactor.Summary, context_window: 200_000},
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

- When `:context_window` is set (for example, to your model's limit or a local
  server's `--ctx-size`), the strategy reads the token usage the provider
  reported for the last call. It compacts once that usage passes the window
  less `:reserve`. `:reserve` defaults to a fifth of the window. It leaves room
  for the summary call and for tool results added since the last call. Set a
  larger `:reserve` to compact earlier:

  ```elixir
  compactor: {Pea.Compactor.Summary, context_window: 200_000, reserve: 60_000}
  ```

- Before the first call, and right after a compaction, there is no usage to
  read. The session compacts if the provider rejects the request with a
  `:context_overflow` error.
- When `:context_window` is omitted, the session compacts only after the
  provider rejects a request with a `:context_overflow` error.
- When `:compactor` is omitted, the session never compacts.

## Choose a built-in strategy

Pea ships with two `Pea.Compactor` strategies:

- **Summarize the history (`Pea.Compactor.Summary`)** replaces the history
  with one model-written summary. The summary call uses the session's model
  with a 16,000-token cap. Set `:max_tokens` to change the cap and `:prompt` to
  change the system prompt. Pass `:model` to write summaries with a different
  model. That model keeps its own options, so set its effort there:

  ```elixir
  cheap = Pea.Model.new(Pea.API.LocalMessages, "qwen3-1.7b", base_url: "http://127.0.0.1:8080")

  compactor: {Pea.Compactor.Summary, context_window: 200_000, model: cheap, max_tokens: 8_000}
  ```

- **Spill the history to a file (`Pea.Compactor.SpillToFile`)** writes the
  history to a JSONL file and replaces it with a note naming the file. Pair it
  with `Pea.Tool.Read` so the model can read the file:

  ```elixir
  {:ok, session} =
    Pea.start_session(
      compactor: {Pea.Compactor.SpillToFile, context_window: 200_000, dir: "/var/pea"},
      tools: [Pea.Tool.Read],
      model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
    )
  ```

  `Pea.Compactor.SpillToFile` writes files to `:dir` in the session's env.
  `:dir` defaults to `/tmp/pea`.

Refer to `Pea.Compactor.Summary` and `Pea.Compactor.SpillToFile` for full
option details, or see
[How to write a compaction strategy](how-to-write-a-compaction-strategy.md) to
implement your own.

## Match compaction entries in a subscriber

When a compaction succeeds, the session records a
`Pea.Session.Entry.Compaction` struct in the log and emits it in an
`{:entries, entries}` event before the next model call. The compaction replaces
every entry before it in the context. Storage keeps the original entries. Add a `handle_info/2` clause to your subscriber to inspect it:

```elixir
def handle_info(
      {:pea_session, _session, {:entries, [%Pea.Session.Entry.Compaction{} = entry]}},
      session
    ) do
  entry.strategy  #=> "summary"
  entry.usage     #=> %Pea.Usage{...} spent by the summarizing call, or nil
  entry.summary   #=> summary or file note sent on subsequent model calls
  {:noreply, session}
end
```

## Handle compaction failures

If a compaction strategy fails (for example, the summarizing model call fails or
returns blank text), the session records a `Pea.Session.Entry.Error` with
`phase: "compact"`.

- Before a call, the call goes out against the uncompacted history. The
  strategy is not asked again until the next turn.
- After the provider rejects a request with a `:context_overflow` error, the
  session ends the turn with `{:turn_end, {:error, error}}`.

Match the error entry in a subscriber:

```elixir
def handle_info(
      {:pea_session, _session,
       {:entries, [%Pea.Session.Entry.Error{phase: "compact"} = entry]}},
      session
    ) do
  IO.puts("compaction failed (#{entry.error.type}): #{entry.error.message}")
  {:noreply, session}
end
```

Sending another message with `Pea.send/2` starts a new turn, and the strategy
is asked again.
