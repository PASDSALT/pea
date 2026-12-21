# How to write a tool

This guide shows how to implement the `Pea.Tool` behaviour, register your tool
with a session, and test it in isolation with `Pea.Tool.run/3`. You need a
running session to use the tool with a model; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Implement the Pea.Tool behaviour

Create a module that declares `@behaviour Pea.Tool` and implements
`c:Pea.Tool.spec/1`, `c:Pea.Tool.options/0`, `c:Pea.Tool.execution_mode/0`, and
`c:Pea.Tool.execute/2`:

```elixir
defmodule MyApp.Tools.ListFiles do
  @behaviour Pea.Tool

  alias Pea.Tool.Context

  @impl Pea.Tool
  def spec(_opts) do
    Pea.API.ToolDecl.new("list_files", "List the entries of a directory.", %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "Directory, relative to the root."
        }
      },
      "required" => ["path"]
    })
  end

  @impl Pea.Tool
  def options, do: []

  @impl Pea.Tool
  def execution_mode, do: :parallel

  @impl Pea.Tool
  def execute(%{"path" => path}, %Context{} = context) do
    case File.ls(Path.expand(path, context.root)) do
      {:ok, entries} -> {:ok, Enum.join(Enum.sort(entries), "\n")}
      {:error, reason} -> {:error, "list_files: #{:file.format_error(reason)}"}
    end
  end
end
```

Keep these guidelines in mind when implementing callbacks:

- **Input validation (`c:Pea.Tool.spec/1`)** — Express argument constraints in
  the JSON Schema (`"minLength"`, `"minimum"`, `"enum"`, `"required"`).
  `Pea.Tool.run/3` validates arguments against `input_schema` before calling
  `c:Pea.Tool.execute/2`, so your callback only receives valid, string-keyed
  arguments.
- **Execution mode (`c:Pea.Tool.execution_mode/0`)** — Return `:parallel` for
  read-only or independent tools, or `:sequential` for tools with side effects
  that must not overlap (if any tool in a model batch declares `:sequential`,
  the entire batch runs sequentially).
- **Return values (`c:Pea.Tool.execute/2`)** — Return `{:ok, content}` or
  `{:error, content}`, where `content` is a string or a list of
  `t:Pea.Content.t/0` blocks. Format error strings as actionable messages for
  the model.
- **Progress streaming** — For long-running foreground tools, call
  `Pea.Tool.Context.progress(context, {:output, chunk})` to emit
  `{:tool_output, tool_call_id, chunk}` events to session subscribers.

Refer to `Pea.Tool`, `Pea.Tool.Context`, and `Pea.Tool.FS` for full API details.

## Add the tool to a session

Pass your module in the `:tools` list of `Pea.start_session/1`. If your tool
accepts per-tool configuration, pass a `{module, opts}` tuple; those options are
delivered to `c:Pea.Tool.spec/1` and placed on `context.opts` (readable via
`Pea.Tool.Context.opt/3`):

```elixir
{:ok, session} =
  Pea.start_session(
    tools: [
      {Pea.Tool.Read, max_bytes: 200_000},
      Pea.Tool.Bash,
      MyApp.Tools.ListFiles
    ],
    root: File.cwd!(),
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

:ok = Pea.send(session, "What files are in lib/?")
```

`:root` defaults to `File.cwd!/0`. `Pea.start_session/1` raises `ArgumentError`
if two tools in `:tools` declare the same name or if an entry is not a valid
`t:Pea.Tool.t/0`.

## Test the tool with Pea.Tool.run/3

Call `Pea.Tool.run/3` with a `Pea.Tool.Context` (setting `:tool_call_id` and
`:root`) to test schema validation and execution without starting a session:

```elixir
defmodule MyApp.Tools.ListFilesTest do
  use ExUnit.Case, async: true

  alias Pea.Tool.Context

  setup do
    {:ok, context: Context.new(root: File.cwd!(), tool_call_id: "call_1")}
  end

  test "lists a directory sorted alphabetically", %{context: context} do
    result = Pea.Tool.run(MyApp.Tools.ListFiles, %{"path" => "lib"}, context)

    refute result.error?
    assert Pea.Message.text(result) =~ "pea.ex"
  end

  test "returns an error result for a missing directory", %{context: context} do
    result = Pea.Tool.run(MyApp.Tools.ListFiles, %{"path" => "nope"}, context)

    assert result.error?
    assert Pea.Message.text(result) == "list_files: no such file or directory"
  end

  test "rejects invalid arguments before execute/2 runs", %{context: context} do
    result = Pea.Tool.run(MyApp.Tools.ListFiles, %{"path" => 42}, context)

    assert result.error?

    assert Pea.Message.text(result) ==
             ~s(list_files: invalid arguments:\n"path": value is not of type string)
  end
end
```
