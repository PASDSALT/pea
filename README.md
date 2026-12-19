# Pea

**Pea** (Pat's Elixir Agent) is a modular LLM agent harness written in Elixir. It runs multi-turn AI agent sessions as supervised Erlang/OTP state machines—streaming responses from a model, validating and executing tool calls, managing long-running background tasks and subagents, compacting long histories, persisting append-only conversation logs, and recovering cleanly from crashes.

Pea is built around local-first defaults and explicit Elixir behaviours so you can swap any piece—model providers, tools, execution environments, storage backends, compaction strategies, or codemode script runtimes—without rewriting the agent loop. Out of the box, it connects to a local `llama-server` with no API keys required.

> **Note:** Pea is an embeddable Elixir library (the agent core and OTP runtime), not a standalone CLI, terminal UI, or chat app—though it is designed to power any of those. Out of the box it ships with a local `llama-server` provider, unisolated host execution, file, shell, task, and subagent tools, and in-memory or JSONL storage; cloud model providers, isolated sandbox environments (containers or Linux namespaces), database storage adapters, and JavaScript codemode runtimes plug in through Pea's behaviours.

## Why this exists

An LLM agent looks like a short `while` loop until it has to do real work. Once an agent reads files, runs shell commands, spawns subtasks, hits rate limits, overflows a context window, and takes mid-turn corrections from a user, that loop becomes a concurrent state machine with real failure modes:

- **Tangled state and I/O make edge cases hard to trust.** Mixing HTTP streaming, retry timers, tool execution, compaction, and user interruptions inside one imperative loop makes it painful to test what happens when events collide—such as a context overflow arriving while a user message is queued.
- **Mutable message lists destroy history and break on crashes.** Keeping a single in-memory list of provider messages and rewriting it in place during compaction or error recovery erases the original audit trail and risks leaving dangling tool calls that provider APIs reject if a process restarts mid-turn.
- **Hardwired infrastructure locks you in.** Coupling the agent loop directly to one cloud API, one host filesystem, or one database makes it awkward to develop against local models, isolate shell commands in a container or VM, or swap storage and compaction strategies across deployments.

Pea takes the opposite approach:

- **Functional core, OTP runtime.** All conversation rules live in `Pea.Core`, a pure state machine with no I/O, processes, or clocks. A `:gen_statem` process (`Pea.Runtime.Server`) inside a per-session supervisor executes the effects, streams events to subscribers, retries transient failures, and recovers cleanly from storage after a crash.
- **Append-only session logs.** Every message, tool result, notification, compaction, error, and interruption is appended to storage as an immutable entry. The message list sent to the model is projected fresh from that log on each call, so compaction is non-destructive and the full history stays inspectable.
- **Behaviours at every boundary.** Providers, tools, background tasks, session environments, storage backends, compactors, and codemode runtimes are all Elixir behaviours—most backed by reusable conformance test suites—so local defaults work immediately and custom or companion backends drop in cleanly.

Pea is published under [PASDSALT](https://github.com/PASDSALT), where it powers local coding-agent runs and harness experiments, and stands on its own as a general-purpose Elixir library for building LLM agents.

## How it works

Each agent session combines four layers:

- **Pure core and OTP state machine ([Core and runtime](guides/topics/core-and-runtime.md)).** `Pea.Core.step/2` takes an immutable `Pea.Core.State` and an input and returns `{effects, next_state}`. `Pea.Runtime.Server` (`:gen_statem`) inside a per-session `Pea.Runtime.SessionSupervisor` carries out those five effects—emitting log entries, calling the model, running tools, compacting context, and halting turns—while broadcasting streaming `{:pea_session, session_id, event}` messages to subscribers, backing off on transient provider errors (`Pea.Retry`), queueing mid-turn messages and `:steer` / `:stop` interrupts (`Pea.interrupt/2`), and resuming from storage if restarted.
- **Append-only log and projected context ([The session log and context](guides/topics/the-session-log-and-context.md)).** Every conversation event is written once under a contiguous `{session_id, seq}` key. Before each model call, `Pea.Session` projects the log into a valid, provider-neutral request—starting from the latest compaction and filtering out failed generations—without modifying stored history.
- **Tools, background tasks, subagents, and codemode.** Tools (`Pea.Tool`) declare JSON Schemas validated at startup and on every call, and run in parallel when side-effect-free or sequentially when stateful. Long-running work can run as supervised `Pea.BackgroundTask` processes (shell commands or child `Pea.BackgroundTask.Agent` subagent sessions) that stream output and notify the parent session on completion. With a pluggable JavaScript runtime (`Pea.Codemode.Runtime`), `Pea.Tool.Codemode` lets a model batch multiple tool calls in a single script so intermediate data stays out of the conversation context.
- **Session-scoped environments ([Environments](guides/topics/environments.md)).** Built-in file tools (`Pea.Tool.Read`, `Pea.Tool.Write`, `Pea.Tool.Edit`) and shell commands (`Pea.Tool.Bash`) all route through a single `Pea.Env` that lives for the entire session rather than a single command. Scratch files in `/tmp` and background processes persist across turns, timed-out foreground commands can hand off cleanly to background tasks, and isolated drivers (containers, Linux namespaces, or remote VMs) can enforce their own boundaries without changing tool code.

## What ships in the box

| Extension point | Behaviour | Built-in defaults | Conformance suite |
| --- | --- | --- | --- |
| **Model provider** | `Pea.API.Provider` (`Pea.API.Messages` helper for `/v1/messages` SSE) | `Pea.API.LlamaCpp` (local `llama-server`) | `Pea.API.Provider.ConformanceTest` |
| **Tools** | `Pea.Tool` | `Pea.Tool.Read` (text & images), `Pea.Tool.Write`, `Pea.Tool.Edit`, `Pea.Tool.Bash`, `Pea.Tool.ListTasks`, `Pea.Tool.ManageTask`, `Pea.Tool.Agent`, `Pea.Tool.Codemode` | — |
| **Background tasks** | `Pea.BackgroundTask` | `Pea.BackgroundTask.Bash`, `Pea.BackgroundTask.Agent` | `Pea.BackgroundTask.ConformanceTest` |
| **Environment** | `Pea.Env` | `Pea.Env.Local` (unisolated host; `Pea.Env.Port` helper for process drivers) | `Pea.Env.ConformanceTest` |
| **Session storage** | `Pea.Storage` | `Pea.Storage.Buffer` (ETS write buffer with TTL; default store), `Pea.Storage.Jsonl` (one JSONL file per session), `Pea.Storage.Memory` (ETS table) | `Pea.Storage.ConformanceTest` |
| **Compaction** | `Pea.Compactor` | `Pea.Compactor.Summary` (model-generated summary), `Pea.Compactor.SpillToFile` (writes entries to JSONL in the env without a model call) | — |
| **Codemode runtime** | `Pea.Codemode.Runtime` | Bring your own JS runtime (protocol spec included; `Pea.Tool.Codemode` driver built in) | `Pea.Codemode.ConformanceTest` |

Pea also includes `:telemetry` instrumentation (`Pea.Runtime.Telemetry`), configurable exponential-backoff retries (`Pea.Retry`), and `Pea.API.LoopbackServer` for deterministic offline HTTP/SSE testing.

## Try it

Requires Elixir 1.20 or later (tested on Elixir 1.20.4 and Erlang/OTP 29).

### Install

Add `:pea` to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:pea, github: "PASDSALT/pea", tag: "v0.1.0"}
  ]
end
```

### Quickstart with a local `llama-server`

Start a local `llama-server` serving a model (such as `qwen3-8b`) on port `8080`:

```sh
llama-server --models-dir ~/models --jinja --port 8080
```

Then start a `GenServer` that owns a session and streams text deltas as they arrive:

```elixir
defmodule Assistant do
  use GenServer

  def start_link(model), do: GenServer.start_link(__MODULE__, model)

  # Start a session and subscribe this process to its events.
  @impl true
  def init(model) do
    Pea.start_session(model: model)
  end

  # Send the agent a user message.
  @impl true
  def handle_cast({:prompt, txt}, session) do
    Pea.send(session, txt)
    {:noreply, session}
  end

  # Receive streamed text deltas.
  @impl true
  def handle_info({:pea_session, _session, {:text_delta, _index, delta}}, session) do
    IO.write(delta)
    {:noreply, session}
  end

  def handle_info({:pea_session, _session, _event}, session), do: {:noreply, session}
end

model = Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b")
{:ok, assistant} = Assistant.start_link(model)
:ok = GenServer.cast(assistant, {:prompt, "Write a haiku about falcons."})
```

For a step-by-step walkthrough that adds file tools, builds a custom directory-listing tool, runs multi-turn conversations, and inspects the stored session log, follow the [Build a code-reading agent](guides/getting-started/build-a-code-reading-agent.md) tutorial.

### Run the test suite (no `llama-server` or API keys needed)

From a checkout of this repository, install locked dependencies and run the offline test suite or full quality gate:

```sh
mix deps.get --check-locked
mix test
mix check
```

- `mix test` runs the offline suite across 77 test files (unit, integration, replay, doctests, and property-based tests using synthetic fixtures and `Pea.API.LoopbackServer`), excluding the 12 live tests tagged `:llama_router`. No network access, local model server, or API keys are required.
- `mix check` runs formatting (`format --check-formatted`), strict compilation (`compile --warnings-as-errors`), `credo --strict`, ExDoc (`docs --warnings-as-errors`), `mix test`, and Dialyzer.
- To also run the live tests against a local `llama-server`, run `mix test --include llama_router` (see `test/pea/api/llama_cpp/router_live_test.exs` for the expected server flags).

## Guides

### Tutorial

- [Build a code-reading agent](guides/getting-started/build-a-code-reading-agent.md)

### Topics

- [Core and runtime](guides/topics/core-and-runtime.md)
- [The session log and context](guides/topics/the-session-log-and-context.md)
- [Environments](guides/topics/environments.md)

### How-to guides

**Sessions and models**

- [How to run an agent session](guides/howtos/how-to-run-an-agent-session.md)
- [How to steer a running session](guides/howtos/how-to-steer-a-running-session.md)
- [How to call a model directly](guides/howtos/how-to-call-a-model-directly.md)
- [How to send and read images](guides/howtos/how-to-send-and-read-images.md)
- [How to set up credentials](guides/howtos/how-to-set-up-credentials.md)
- [How to implement a new provider](guides/howtos/how-to-implement-a-new-provider.md)
- [How to configure retries](guides/howtos/how-to-configure-retries.md)

**Tools, background tasks, subagents, and codemode**

- [How to write a tool](guides/howtos/how-to-write-a-tool.md)
- [How to run a background task](guides/howtos/how-to-run-a-background-task.md)
- [How to write a background task](guides/howtos/how-to-write-a-background-task.md)
- [How to send a notification](guides/howtos/how-to-send-a-notification.md)
- [How to run a subagent](guides/howtos/how-to-run-a-subagent.md)
- [How to batch tool calls with codemode](guides/howtos/how-to-batch-tool-calls-with-codemode.md)
- [How to implement a codemode runtime](guides/howtos/how-to-implement-a-codemode-runtime.md)

**Environments, storage, and compaction**

- [How to run a session in an env](guides/howtos/how-to-run-a-session-in-an-env.md)
- [How to write an env driver](guides/howtos/how-to-write-an-env-driver.md)
- [How to write a storage adapter](guides/howtos/how-to-write-a-storage-adapter.md)
- [How to buffer storage writes](guides/howtos/how-to-buffer-storage-writes.md)
- [How to configure compaction](guides/howtos/how-to-configure-compaction.md)
- [How to write a compaction strategy](guides/howtos/how-to-write-a-compaction-strategy.md)

### Reference

- [Codemode runtime protocol v1](guides/reference/codemode-runtime-protocol.md)

## License and dependencies

The MIT License covers Pea's original code, tests, fixtures, and documentation in this repository.

Mix fetches dependencies separately from Hex, each under its own license:

- **Runtime:** [finch](https://hex.pm/packages/finch) (MIT), [castore](https://hex.pm/packages/castore) (Apache 2.0), [uniq](https://hex.pm/packages/uniq) (Apache 2.0), [telemetry](https://hex.pm/packages/telemetry) (Apache 2.0), [nimble_options](https://hex.pm/packages/nimble_options) (Apache 2.0), and [jsv](https://hex.pm/packages/jsv) (Apache 2.0), along with their transitive Hex dependencies.
- **Development and test:** [credo](https://hex.pm/packages/credo) (MIT), [dialyxir](https://hex.pm/packages/dialyxir) (Apache 2.0), [ex_doc](https://hex.pm/packages/ex_doc) (Apache 2.0), and [stream_data](https://hex.pm/packages/stream_data) (Apache 2.0).
