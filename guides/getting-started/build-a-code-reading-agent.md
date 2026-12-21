# Build a code-reading agent

In this tutorial we will build an agent in `iex` that lists directories, reads
Elixir source files, and streams answers to the terminal across multiple turns,
then inspect the session log it recorded in `Pea.Storage`.

## Prerequisites

Use Elixir 1.20 or later. On a supported Apple silicon Mac, follow the [Splash quickstart](https://github.com/incoai/splash#quick-start)
to install Splash and start a model in one terminal.

```sh
brew install incoai/tap/splash
splash serve --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M
```

Wait for `Ready` and leave the server running. The first run downloads the model.
`Pea.API.LocalMessages` connects to `http://127.0.0.1:8000` by default.
If you choose a different model, use its exact ID in `Pea.Model.new/3` below.

You can also use llama.cpp or another server with streaming Anthropic Messages
and tool calls. For llama.cpp on port 8080, use the model ID it serves and pass
`base_url: "http://127.0.0.1:8080"` to `Pea.Model.new/3`.

In a second terminal, fetch dependencies in the `pea` checkout and start `iex`:

```sh
mix deps.get
iex -S mix
```

## 1. Make a first model call

Before starting a session, we build a `Pea.Model` struct for the built-in
`Pea.API.LocalMessages` provider and send a single synchronous request with
`Pea.API.collect/3` to verify that Splash is reachable:

```elixir
model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")

context =
  Pea.API.Context.new(
    system: "Answer in one sentence.",
    messages: [Pea.Message.user("What is pattern matching in Elixir?")]
  )

{:ok, reply} = Pea.API.collect(context, model)
Pea.Message.text(reply)
```

You should see a one-sentence string such as:

```elixir
"Pattern matching in Elixir binds variables and destructures data by comparing the shape and values of a term against a pattern."
```

## 2. Start a session and inspect its events

Now we start a stateful session with `Pea.start_session/1`, giving it
`Pea.Tool.Read` so it can read files in the current directory:

```elixir
{:ok, session} =
  Pea.start_session(
    session_id: "reader-1",
    system: "Be concise.",
    tools: [Pea.Tool.Read],
    root: File.cwd!(),
    model: model
  )
```

Notice that `Pea.start_session/1` returned `{:ok, "reader-1"}` and subscribed
our `iex` process to the session's events. Send a prompt asking about `mix.exs`:

```elixir
:ok = Pea.send(session, "Read mix.exs and tell me the Elixir version requirement.")
```

Wait a moment for the turn to finish (`Pea.status(session)` returns `:idle`),
then flush the `iex` mailbox to see the messages the session sent:

```elixir
flush()
```

You should see a sequence of `{:pea_session, "reader-1", event}` messages ending
with `{:turn_end, :stop}`:

```elixir
{:pea_session, "reader-1", {:entries, [%Pea.Session.Entry.UserMessage{seq: 0, ...}]}}
{:pea_session, "reader-1", {:toolcall_start, 0}}
{:pea_session, "reader-1", {:toolcall_delta, 0, "{\"path\":\"mix.exs\"}"}}
{:pea_session, "reader-1", {:toolcall_end, 0, %Pea.Content.ToolCall{name: "read", arguments: %{"path" => "mix.exs"}}}}
{:pea_session, "reader-1", {:message_end, :tool_use, %Pea.Message.Assistant{stop_reason: :tool_use, ...}}}
{:pea_session, "reader-1", {:entries, [%Pea.Session.Entry.AssistantMessage{seq: 1, ...}]}}
{:pea_session, "reader-1", {:entries, [%Pea.Session.Entry.ToolResult{seq: 2, name: "read", ...}]}}
{:pea_session, "reader-1", {:text_start, 0}}
{:pea_session, "reader-1", {:text_delta, 0, "The Elixir version requirement is `~> 1.20`."}}
{:pea_session, "reader-1", {:text_end, 0, "The Elixir version requirement is `~> 1.20`."}}
{:pea_session, "reader-1", {:message_end, :stop, %Pea.Message.Assistant{stop_reason: :stop, ...}}}
{:pea_session, "reader-1", {:entries, [%Pea.Session.Entry.AssistantMessage{seq: 3, ...}]}}
{:pea_session, "reader-1", {:turn_end, :stop}}
:ok
```

Notice that a single turn made two model calls:

1. The first call ended with `:tool_use`, and the session automatically ran
   `Pea.Tool.Read` and recorded a `Pea.Session.Entry.ToolResult` at `seq: 2`.
2. The second call streamed the final answer and ended the turn with
   `{:turn_end, :stop}`.

Stop `"reader-1"` before moving on:

```elixir
:ok = Pea.stop_session(session)
```

## 3. Write a ListFiles tool

`Pea.Tool.Read` reads a file when the model already knows its path. To let the
agent discover files on its own, we define a `ListFiles` module implementing
`Pea.Tool` right in `iex`:

```elixir
defmodule ListFiles do
  @behaviour Pea.Tool

  alias Pea.Tool.{Context, FS}

  @impl Pea.Tool
  def spec(_opts) do
    Pea.API.ToolDecl.new("list_files", "List the entries in a directory.", %{
      "type" => "object",
      "properties" => %{"path" => FS.path_property()},
      "required" => ["path"]
    })
  end

  @impl Pea.Tool
  def options, do: []

  @impl Pea.Tool
  def execution_mode, do: :parallel

  @impl Pea.Tool
  def execute(%{"path" => path}, %Context{} = context) do
    resolved = FS.resolve(path, context)

    case File.ls(resolved) do
      {:ok, entries} -> {:ok, Enum.join(Enum.sort(entries), "\n")}
      {:error, reason} -> {:error, "list_files: #{:file.format_error(reason)}"}
    end
  end
end
```

Test `ListFiles` directly with `Pea.Tool.run/3`:

```elixir
context = Pea.Tool.Context.new(root: File.cwd!(), tool_call_id: "call_1")
result = Pea.Tool.run(ListFiles, %{"path" => "lib/pea/env"}, context)
IO.puts(Pea.Message.text(result))
```

You should see the files in `lib/pea/env`:

```text
conformance_test.ex
local.ex
port.ex
```

## 4. Stream turns in a GenServer subscriber

Instead of flushing raw tuples in `iex`, we wrap our session in a `GenServer`
that prints each tool call and streams text deltas as they arrive:

```elixir
defmodule CodeReader do
  use GenServer

  alias Pea.Session.Entry.AssistantMessage

  def start_link(model), do: GenServer.start_link(__MODULE__, model)

  def ask(reader, prompt), do: GenServer.cast(reader, {:ask, prompt})

  @impl true
  def init(model) do
    Pea.start_session(
      session_id: "reader-2",
      system: "You are a concise Elixir code reader. Use list_files and read to inspect code.",
      tools: [ListFiles, Pea.Tool.Read],
      root: File.cwd!(),
      model: model
    )
  end

  @impl true
  def handle_cast({:ask, prompt}, session) do
    :ok = Pea.send(session, prompt)
    {:noreply, session}
  end

  @impl true
  def handle_info({:pea_session, _session, {:entries, entries}}, session) do
    for %AssistantMessage{message: message} <- entries,
        %Pea.Content.ToolCall{name: name, arguments: args} <- Pea.Message.tool_calls(message) do
      IO.puts("[tool] #{name} #{inspect(args)}")
    end

    {:noreply, session}
  end

  def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
    IO.write(delta)
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, {:turn_end, :stop}}, session) do
    IO.puts("\n--- turn complete ---")
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
end
```

Start `CodeReader` and ask it to explore `lib/pea/env`:

```elixir
{:ok, reader} = CodeReader.start_link(model)
CodeReader.ask(reader, "List the files in lib/pea/env, then read local.ex and tell me what Pea.Env.Local does in one sentence.")
```

You should see the tool calls print first, followed by the streamed response:

```text
[tool] list_files %{"path" => "lib/pea/env"}
[tool] read %{"path" => "lib/pea/env/local.ex"}
`Pea.Env.Local` runs a session's shell commands via `Pea.Env.Port` and performs file operations directly on the host with no isolation.
--- turn complete ---
```

## 5. Send a follow-up question and inspect the log

Because the session keeps its conversation log in storage, we can ask a
follow-up question that builds on the file it just read:

```elixir
CodeReader.ask(reader, "How does its write/3 function replace a file?")
```

Notice that the agent answers immediately without calling `read` a second time:

```text
`Pea.Env.Local.write/3` writes the contents to a temporary file alongside the target, preserves the existing file's mode, and renames the temporary file into place.
--- turn complete ---
```

Now read the stored log for `"reader-2"` from `Pea.Storage.default/0`:

```elixir
{:ok, entries} = Pea.Storage.read_session(Pea.Storage.default(), "reader-2")
Enum.map(entries, fn entry -> {entry.seq, entry.type} end)
```

You should see every entry recorded across both turns in contiguous `seq` order:

```elixir
[
  {0, :user_message},
  {1, :assistant_message},
  {2, :tool_result},
  {3, :assistant_message},
  {4, :tool_result},
  {5, :assistant_message},
  {6, :user_message},
  {7, :assistant_message}
]
```

Stop the session when you are done:

```elixir
:ok = Pea.stop_session("reader-2")
```

## Recap

We made a direct model call with `Pea.API.collect/3`, started a session with
`Pea.start_session/1`, wrote a custom `ListFiles` tool implementing `Pea.Tool`,
streamed tool calls and text deltas in a `GenServer` subscriber, ran a
multi-turn conversation, and read the persisted session log back from
`Pea.Storage`.

## Next steps

- [How to run an agent session](../howtos/how-to-run-an-agent-session.md) for persisting
  and resuming sessions, supervising sessions in your application tree, and
  handling turn errors.
- [How to steer a running session](../howtos/how-to-steer-a-running-session.md) for
  queueing messages mid-turn and interrupting a turn with `Pea.interrupt/2`.
- [How to write a tool](../howtos/how-to-write-a-tool.md) for argument validation,
  progress events, and testing tools in isolation.
- [How to run a session in an env](../howtos/how-to-run-a-session-in-an-env.md) for
  isolating a session's shell commands and file operations with `Pea.Env`.
- [How to configure compaction](../howtos/how-to-configure-compaction.md) for keeping long
  sessions within a model's context window.
