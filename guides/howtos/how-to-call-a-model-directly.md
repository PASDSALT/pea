# How to call a model directly

This guide shows how to make synchronous and streaming LLM requests directly
with `Pea.API` without starting a session process, run tool calls manually
against `Pea.API.Context`, and build an API request from a stored session log.
A local Messages server (such as Splash or `llama-server`) needs no credentials
by default; if your provider requires credentials, see
[How to set up credentials](how-to-set-up-credentials.md).

## Make a synchronous call with Pea.API.collect/3

Build a `Pea.Model` with `Pea.Model.new/3` and a `Pea.API.Context` with
`Pea.API.Context.new/1`, then call `Pea.API.collect/3` to block until the full
`Pea.Message.Assistant` is assembled:

```elixir
model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M", max_tokens: 1024)

context =
  Pea.API.Context.new(
    system: "Answer in one sentence.",
    messages: [Pea.Message.user("What is a fold in functional programming?")]
  )

{:ok, assistant} = Pea.API.collect(context, model, timeout: 30_000)

Pea.Message.text(assistant)
#=> "A fold reduces a collection to a single value by applying a combining function to each element."

assistant.usage
#=> %Pea.Usage{input_tokens: 24, output_tokens: 19, ...}
```

To continue the conversation on a subsequent call, append the assistant's reply
and the next user message with `Pea.API.Context.append/2`:

```elixir
context =
  context
  |> Pea.API.Context.append(assistant)
  |> Pea.API.Context.append(Pea.Message.user("Show a one-line Elixir example."))

{:ok, follow_up} = Pea.API.collect(context, model)
```

When `:timeout` is omitted, `Pea.API.collect/3` waits up to five times
`Pea.Config.receive_timeout/0`. If the call fails, `Pea.API.collect/3` returns
`{:error, %Pea.Error{}}` (with any partially streamed response attached at
`error.partial`).

## Stream events with Pea.API.stream/2

Call `Pea.API.stream/2` to start an asynchronous request owned by the calling
process. Events arrive in the caller's mailbox as `{:pea, ref, event}`
(`t:Pea.API.Event.message/0`), where `ref` matches `stream.ref`:

```elixir
defmodule MyApp.Streamer do
  use GenServer

  def start_link({context, model}) do
    GenServer.start_link(__MODULE__, {context, model})
  end

  @impl true
  def init({context, model}) do
    {:ok, stream} = Pea.API.stream(context, model)
    {:ok, %{stream: stream}}
  end

  @impl true
  def handle_info(
        {:pea, ref, {:text_delta, _index, delta}},
        %{stream: %Pea.API.Stream{ref: ref}} = state
      ) do
    IO.write(delta)
    {:noreply, state}
  end

  def handle_info(
        {:pea, ref, {:message_end, _stop_reason, _message}},
        %{stream: %Pea.API.Stream{ref: ref} = stream} = state
      ) do
    Pea.API.Stream.demonitor(stream)
    {:stop, :normal, %{state | stream: nil}}
  end

  def handle_info(
        {:pea, ref, {:error, _kind, _partial, error}},
        %{stream: %Pea.API.Stream{ref: ref} = stream} = state
      ) do
    Pea.API.Stream.demonitor(stream)
    IO.puts("stream failed: #{error.message || inspect(error.type)}")
    {:stop, :normal, %{state | stream: nil}}
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{stream: %Pea.API.Stream{monitor: monitor}} = state
      ) do
    error = Pea.API.Stream.crashed(reason)
    IO.puts("request crashed: #{inspect(error.detail.reason)}")
    {:stop, :normal, %{state | stream: nil}}
  end

  def handle_info({:pea, ref, _event}, %{stream: %Pea.API.Stream{ref: ref}} = state) do
    {:noreply, state}
  end
end
```

Every started stream ends with exactly one terminal event
(`{:message_end, stop_reason, message}` or `{:error, kind, partial, error}`).
Call `Pea.API.Stream.demonitor/1` when handling the terminal event to flush the
request process's `:DOWN` message.

To cancel an in-flight generation, call `Pea.API.cancel/1`. The stream closes
the connection and still delivers a terminal `{:error, :aborted, partial, error}`
event:

```elixir
:ok = Pea.API.cancel(stream)
```

## Declare tools and execute tool calls manually

Pass `t:Pea.API.ToolDecl.t/0` structs (built with `Pea.API.ToolDecl.new/4` or
extracted from a `Pea.Tool` via `Pea.Tool.spec/1`) under `:tools` in
`Pea.API.Context.new/1`:

```elixir
context =
  Pea.API.Context.new(
    messages: [Pea.Message.user("How many lines are in mix.exs?")],
    tools: [Pea.Tool.spec(Pea.Tool.Read)]
  )

{:ok, assistant} = Pea.API.collect(context, model)
```

When `assistant.stop_reason == :tool_use`, extract the requested calls with
`Pea.Message.tool_calls/1`, run each call with `Pea.Tool.run/3`, and append the
assistant message and tool results to the context before calling the model
again:

```elixir
tool_context = Pea.Tool.Context.new(root: File.cwd!())

results =
  for call <- Pea.Message.tool_calls(assistant) do
    Pea.Tool.run(Pea.Tool.Read, call.arguments, %{tool_context | tool_call_id: call.id})
  end

context =
  context
  |> Pea.API.Context.append(assistant)
  |> Pea.API.Context.append(results)

{:ok, final_reply} = Pea.API.collect(context, model)
```

## Build a Pea.API.Context from a stored session log

To run a standalone model call against a session log stored in `Pea.Storage`
(for example, to generate a title, extract structured output, or summarize a
conversation), order the entries with `Pea.Session.Log.order/1`, build a
`Pea.Session.Context` with `Pea.Session.context/2`, and convert it with
`Pea.Session.to_api_context/2`:

```elixir
{:ok, entries} = Pea.Storage.read_session(storage, "s1")
{:ok, ordered} = Pea.Session.Log.order(entries)

api_context =
  ordered
  |> Pea.Session.context(system: "Summarize this conversation in three bullet points.")
  |> Pea.Session.to_api_context(:summarization)

{:ok, summary} = Pea.API.collect(api_context, model)
```

Pass `:continuation` (the default) to `Pea.Session.to_api_context/2` to keep
tool-call and thinking blocks intact for a normal follow-up turn, or pass
`:summarization` to flatten tool calls and tool results into plain user/assistant
text blocks.
