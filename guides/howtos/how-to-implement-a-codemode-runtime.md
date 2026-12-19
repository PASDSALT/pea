# How to implement a codemode runtime

This guide shows how to implement the `Pea.Codemode.Runtime` behaviour for an
external JavaScript sandbox executable that speaks
[Codemode runtime protocol v1](../reference/codemode-runtime-protocol.md), test it with
`Pea.Codemode.Client`, and verify it with `Pea.Codemode.ConformanceTest`. To
configure a session to use a runtime, see
[How to batch tool calls with codemode](how-to-batch-tool-calls-with-codemode.md).

## Implement the Pea.Codemode.Runtime behaviour

A codemode runtime is an OS executable that evaluates JavaScript in a sandboxed
VM and communicates with `Pea.Codemode.Client` over `stdin` and `stdout`. Create
a module that declares `@behaviour Pea.Codemode.Runtime` and implements
`c:Pea.Codemode.Runtime.command/1`:

```elixir
defmodule MyApp.Codemode.Deno do
  @behaviour Pea.Codemode.Runtime

  @default_memory_mb 64
  @flags ~w(run --no-prompt --no-config --no-lock --no-remote --no-npm)

  @impl Pea.Codemode.Runtime
  def command(opts) do
    memory_mb = Keyword.get(opts, :memory_mb, @default_memory_mb)
    script = Application.app_dir(:my_app, "priv/runtime.js")
    args = @flags ++ ["--v8-flags=--max-old-space-size=#{memory_mb}", script]

    case find_executable(opts) do
      {:ok, executable} -> {:ok, {executable, args}}
      {:error, _reason} = error -> error
    end
  end

  defp find_executable(opts) do
    case Keyword.fetch(opts, :executable) do
      {:ok, path} ->
        if File.exists?(path), do: {:ok, path}, else: {:error, "deno not found at #{path}"}

      :error ->
        case System.find_executable("deno") do
          nil -> {:error, "deno not found on PATH"}
          path -> {:ok, path}
        end
    end
  end
end
```

When `Pea.Codemode.Client.start/2` starts a runtime:

- If the runtime was configured as `{Module, runtime_opts}`,
  `Pea.Codemode.Client.start/2` merges `:timeout_ms` (default `1_000`) and
  `:memory_mb` (default `64`) into `runtime_opts` and passes the combined list
  to `c:Pea.Codemode.Runtime.command/1`.
- Your `c:Pea.Codemode.Runtime.command/1` callback returns
  `{:ok, {executable_path, args}}` or `{:error, message}` if the executable or
  its assets are missing.
- `Pea.Codemode.Client` spawns `executable_path` via `Port.open/2` and sends the
  `"init"` request over `stdin`.

## Implement the wire protocol in your executable

The executable spawned by `c:Pea.Codemode.Runtime.command/1` must implement
[Codemode runtime protocol v1](../reference/codemode-runtime-protocol.md):

1. **Read newline-delimited JSON requests from `stdin` and write
   newline-delimited JSON responses to `stdout`** — Ignore blank input lines and
   send any internal diagnostics to `stderr`.
2. **Isolate the global environment before `"init"`** — Delete host and WinterCG
   globals (`console`, `setTimeout`, `setInterval`, `queueMicrotask`, `fetch`,
   `require`, `process`, `Deno`, `WebAssembly`, and module loaders) so scripts
   only see standard ECMAScript built-in globals.
3. **Handle `"init"` first** — Evaluate the `"prelude"` string as a classic
   script, record `"timeout_ms"` and `"memory_mb"`, and reply with
   `{"ok": {"protocol": 1, "engine": "<name> <version>"}}`. If `"prelude"` fails
   to parse or throws during evaluation, reply with `{"trap": "<reason>"}` and
   exit with a non-zero status.
4. **Handle `"call"` requests** — For each `{"call": {"method": method, "arg": arg}}`,
   invoke `prelude[method](JSON.stringify(arg))`, drain the ECMAScript Promise
   microtask queue until empty, call `prelude.flush()`, and return its parsed
   JSON string as `{"ok": <json>}`. If the method is missing or throws an
   uncaught exception, return `{"error": "<message and stack>"}` and keep the
   VM alive for subsequent requests.
5. **Enforce resource limits** — If `"init"` or `"call"` exceeds `"timeout_ms"`,
   reply with `{"trap": "timeout"}` and exit with a non-zero status. Cap VM
   memory at `"memory_mb"`.
6. **Exit cleanly on EOF** — When `stdin` closes, exit with status `0`.

See [Codemode runtime protocol v1](../reference/codemode-runtime-protocol.md) for exact
request/response schemas and error cases.

## Smoke-test the runtime with Pea.Codemode.Client

Use `Pea.Codemode.Client.start/2`, `Pea.Codemode.Client.call/3`, and
`Pea.Codemode.Client.stop/1` to interact with your runtime directly from IEx:

```elixir
{:ok, client} =
  Pea.Codemode.Client.start(
    {MyApp.Codemode.Deno, executable: "/usr/local/bin/deno"},
    timeout_ms: 2_000,
    memory_mb: 64
  )

client.engine
#=> "deno 2.9.0 (V8 13.0)"

{:ok, events} =
  Pea.Codemode.Client.call(client, "start", %{
    "code" => "console.log(1 + 2); return 'done'",
    "tools" => []
  })

events
#=> [%{"output" => %{"text" => "3"}}, %{"done" => %{"ok" => true, "value" => "done"}}]

:ok = Pea.Codemode.Client.stop(client)
```

## Verify the runtime with ConformanceTest

Add `use Pea.Codemode.ConformanceTest` to an ExUnit test module to run the full
protocol and `Pea.Tool.Codemode` integration suite against your runtime:

```elixir
defmodule MyApp.Codemode.DenoTest do
  use ExUnit.Case, async: true

  use Pea.Codemode.ConformanceTest,
    runtime: MyApp.Codemode.Deno
end
```

If your runtime needs custom options in tests, pass a `{module, opts}` tuple as
`:runtime`. `Pea.Codemode.ConformanceTest` verifies:

- `"init"` handshake, invalid request handling, and prelude syntax/runtime traps.
- `"call"` execution, Promise microtask draining, and uncaught error recovery.
- Per-request `timeout_ms` traps, `memory_mb` ceilings, and deep recursion
  handling.
- Absence of non-ECMAScript globals (`console`, timers, `fetch`, `WebAssembly`,
  etc.) and status `0` exit on `stdin` EOF.
- End-to-end `Pea.Tool.Codemode` execution calling `Pea.Tool.Read` (parallel)
  and `Pea.Tool.Bash` (sequential) with the production prelude.
