# How to batch tool calls with codemode

This guide shows how to enable `Pea.Tool.Codemode` on a session so the model can
write a single JavaScript script that calls multiple tools, choose which tools
are callable from scripts versus directly by the model, and return structured
data from custom tools to scripts. You need a module implementing
`Pea.Codemode.Runtime` (see
[How to implement a codemode runtime](how-to-implement-a-codemode-runtime.md))
and a running session (see
[How to run an agent session](how-to-run-an-agent-session.md)).

## Enable codemode on a session

Pass `:codemode` options (`:runtime` is required) to `Pea.start_session/1`, and
tag the tools in `:tools` that scripts may call with `codemode: :on` or
`codemode: :only`:

```elixir
{:ok, session} =
  Pea.start_session(
    tools: [
      {Pea.Tool.Read, codemode: :on, max_bytes: 65_536},
      {Pea.Tool.Write, codemode: :on},
      {Pea.Tool.Edit, codemode: :on},
      {Pea.Tool.Bash, codemode: :only}
    ],
    codemode: [
      runtime: MyApp.Codemode.Runtime,
      timeout_ms: 5_000,
      memory_mb: 64
    ],
    root: File.cwd!(),
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

Each tool in `:tools` accepts one of three `:codemode` values:

- `:off` (default) — only the model calls the tool directly; scripts cannot
  call it.
- `:on` — both the model and scripts can call the tool. Because the tool is
  already declared at the top level, `Pea.Tool.Codemode` adds a one-line
  signature for it in the `codemode` tool description.
- `:only` — only scripts can call the tool. The tool is omitted from the
  top-level tool declarations sent to the model, and `Pea.Tool.Codemode` embeds
  its full description and TypeScript input/output signature inside the
  `codemode` tool description.

When at least one tool has `codemode: :on` or `codemode: :only`,
`Pea.Tool.build_list/2` automatically appends `{Pea.Tool.Codemode, ...}` to the
session's tools. Do not add `Pea.Tool.Codemode` to `:tools` yourself;
`Pea.Tool.build_list/2` rejects it so tool lists stay declarative.

Inside a `codemode` script:

- Parallel tools (`execution_mode/0 == :parallel`) called together with
  `Promise.all(...)` execute concurrently up to `System.schedulers_online/0`.
- Sequential tools (`execution_mode/0 == :sequential`, such as `Pea.Tool.Bash`
  or `Pea.Tool.Edit`) wait for any running calls to finish and run one at a
  time in call order.
- Only values passed to `console.log(...)` and the script's final `return` value
  are sent back to the model; intermediate tool results stay out of the
  conversation context.

## Return structured data from a custom tool to scripts

When a script calls `await tools.<name>(args)`, `Pea.Tool.Codemode` invokes
`Pea.Tool.call/3`, which sets `context.caller` to `:codemode`.

- If `c:Pea.Tool.execute/2` returns `{:ok, content}` (a string or list of
  `t:Pea.Content.t/0` structs), `Pea.Tool.call/3` concatenates all text blocks
  into a single string (dropping any image blocks) and resolves the JavaScript
  promise to that string.
- If `c:Pea.Tool.execute/2` returns `{:ok, map}` (a plain map with string keys),
  `Pea.Tool.call/3` validates the map against the tool's `:output_schema` and
  resolves the JavaScript promise to that object.

To return a structured object to scripts while still returning formatted text to
direct model calls, pass `:output_schema` to `Pea.API.ToolDecl.new/4` and branch
on `context.caller` in `c:Pea.Tool.execute/2`:

```elixir
defmodule MyApp.Tools.CountLines do
  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Tool.{Context, FS}

  @output_schema %{
    "type" => "object",
    "properties" => %{
      "path" => %{"type" => "string"},
      "lines" => %{"type" => "integer", "minimum" => 0}
    },
    "required" => ["path", "lines"]
  }

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(
      "count_lines",
      "Count the lines in a file.",
      %{
        "type" => "object",
        "properties" => %{"path" => FS.path_property()},
        "required" => ["path"]
      },
      output_schema: @output_schema
    )
  end

  @impl Pea.Tool
  def options, do: []

  @impl Pea.Tool
  def execution_mode, do: :parallel

  @impl Pea.Tool
  def execute(%{"path" => path}, %Context{} = context) do
    env = Context.env(context)
    resolved = FS.resolve(path, context)

    case FS.read(env, resolved) do
      {:ok, bytes} ->
        lines = bytes |> String.split("\n") |> length()
        format_result(resolved, lines, context.caller)

      {:error, reason} ->
        {:error, "count_lines: #{FS.describe(reason)}"}
    end
  end

  defp format_result(_path, lines, :model), do: {:ok, "#{lines} lines"}

  defp format_result(path, lines, :codemode),
    do: {:ok, %{"path" => path, "lines" => lines}}
end
```

`Pea.Codemode.TypeScript.render/1` converts `:output_schema` into a TypeScript
type expression in the `codemode` tool description (`{lines: number, path: string}`)
so the model knows the exact properties on the resolved value:

```js
const {lines} = await tools.count_lines({path: "mix.exs"});
return lines;
```

## Test script calls with Pea.Tool.call/3

Use `Pea.Tool.call/3` in your ExUnit tests to verify your tool's `:codemode`
branch and `:output_schema` validation without starting a JavaScript runtime:

```elixir
defmodule MyApp.Tools.CountLinesTest do
  use ExUnit.Case, async: true

  alias Pea.Tool.Context

  test "returns structured data matching output_schema for scripts" do
    context = Context.new(root: File.cwd!(), tool_call_id: "c1-1")

    assert {:ok, %{"path" => path, "lines" => lines}} =
             Pea.Tool.call(MyApp.Tools.CountLines, %{"path" => "mix.exs"}, context)

    assert String.ends_with?(path, "/mix.exs")
    assert lines > 0
  end
end
```

If `c:Pea.Tool.execute/2` returns a map that does not conform to
`:output_schema`, `Pea.Tool.call/3` logs a warning and returns
`{:error, "count_lines: returned data that does not match its output schema:..."}`.
See [How to write a tool](how-to-write-a-tool.md) for testing direct model tool
calls with `Pea.Tool.run/3`.
