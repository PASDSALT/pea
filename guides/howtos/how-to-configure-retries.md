# How to configure retries

This guide shows how to customize or disable automatic retries for failed model
calls in a session, and how to observe retry attempts in a subscriber or with
Telemetry. You need a running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Customize the retry policy

By default, every session retries transient model failures (`:rate_limited`,
`:overloaded`, `:server_error`, `:transport`, `:timeout`, `:crash`, and
`:truncated`) up to
12 times using exponential backoff with jitter (`base_ms: 1_000`,
`max_ms: 60_000`, `jitter: 0.25`), honoring any `retry-after` header from the
provider up to `:max_ms`.

To override these settings, pass `:retry` options (or a `Pea.Retry` struct) to
`Pea.start_session/1`:

```elixir
{:ok, session} =
  Pea.start_session(
    retry: [max_retries: 3, base_ms: 500, max_ms: 10_000, jitter: 0.1],
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

Refer to `Pea.Retry` for all policy options and defaults.

## Disable retries

To fail the turn immediately on the first model error without retrying, set
`max_retries: 0`:

```elixir
{:ok, session} =
  Pea.start_session(
    retry: [max_retries: 0],
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

## Change which errors are retried

Pass a 1-arity predicate as `:retryable?` to customize which `t:Pea.Error.t/0`
structs trigger a retry. Delegate the default cases to `Pea.Retry.retryable?/1`:

```elixir
retryable? = fn
  %Pea.Error{type: :protocol} -> true
  error -> Pea.Retry.retryable?(error)
end

{:ok, session} =
  Pea.start_session(
    retry: [retryable?: retryable?],
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

A `:context_overflow` error is never retried regardless of what `:retryable?`
returns; the session hands it to its compactor instead (see
[How to configure compaction](how-to-configure-compaction.md)).

## Match retry events in a subscriber

When a model call fails and is scheduled for retry, subscribers receive the
failed stream's terminal `{:error, :error, partial, error}` event followed by
`{:retrying, attempt, delay_ms}`. Only the final failure that exhausts the retry
policy is recorded to the session log and ends the turn with
`{:turn_end, {:error, error}}`.

Add these `handle_info/2` clauses to your subscriber:

```elixir
def handle_info(
      {:pea_session, _session, {:error, :error, _partial, %Pea.Error{} = error}},
      session
    ) do
  IO.puts("call failed: #{error.status} #{error.provider_code}")
  {:noreply, session}
end

def handle_info({:pea_session, _session, {:retrying, attempt, delay_ms}}, session) do
  IO.puts("retrying in #{delay_ms}ms (attempt #{attempt})")
  {:noreply, session}
end

def handle_info(
      {:pea_session, _session, {:turn_end, {:error, %Pea.Error{} = error}}},
      session
    ) do
  IO.puts("gave up: #{error.message}")
  {:noreply, session}
end
```

While a session is waiting in backoff:

- Calling `Pea.send/2` or `Pea.notify/3` cancels the wait timer, appends the
  new message to the log, and sends the next model call immediately.
- Calling `Pea.interrupt/2` cancels the wait timer and ends the turn with
  `{:turn_end, :aborted}` without making another call.

## Monitor retries with Telemetry

Attach a handler to `[:pea, :session, :call, :retried]` to log or meter retries
across all sessions:

```elixir
:telemetry.attach(
  "pea-retries",
  [:pea, :session, :call, :retried],
  fn _event, %{attempt: attempt, delay_ms: delay_ms}, %{error: error}, _config ->
    Logger.warning("retry #{attempt} in #{delay_ms}ms after #{error.message}")
  end,
  nil
)
```

See `Pea.Runtime.Telemetry` for all session telemetry events.
