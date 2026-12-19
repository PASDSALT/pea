defmodule Pea.Tool.CodemodeTest do
  use ExUnit.Case, async: true

  alias Pea.API.ToolDecl
  alias Pea.Tool.Codemode
  alias Pea.Tool.Context

  @moduletag :tmp_dir

  @init_ok ~s({"ok":{"protocol":1,"engine":"fake 1"}})

  defmodule FakeRuntime do
    # Runs test/fixtures/codemode/fake_runtime.sh with a log path and its actions.
    @behaviour Pea.Codemode.Runtime

    @script Path.expand("../../fixtures/codemode/fake_runtime.sh", __DIR__)

    @impl true
    def command(opts) do
      case Keyword.fetch(opts, :error) do
        {:ok, text} -> {:error, text}
        :error -> {:ok, {@script, [Keyword.fetch!(opts, :log) | Keyword.fetch!(opts, :actions)]}}
      end
    end
  end

  defmodule Echo do
    # Returns its arguments, its tool call id and its options as data.
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("echo", "Echo the arguments", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(arguments, %Context{} = context) do
      {:ok,
       %{
         "args" => arguments,
         "tool_call_id" => context.tool_call_id,
         "opts" => Map.new(context.opts, fn {key, value} -> {to_string(key), inspect(value)} end)
       }}
    end
  end

  defmodule Fail do
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("fail", "Fail", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(_arguments, _context), do: {:error, "fail: no"}
  end

  defmodule Crash do
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("crash", "Crash", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(_arguments, _context), do: raise("boom")
  end

  defmodule Hang do
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("hang", "Never return", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(_arguments, _context), do: Process.sleep(:infinity)
  end

  defmodule Clamped do
    # Fails ahead of the context's deadline, as Pea.Tool.Bash does.
    @behaviour Pea.Tool

    @impl true
    def spec(_opts),
      do: ToolDecl.new("clamped", "Stop before the deadline", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(_arguments, %Context{deadline: deadline}) do
      Process.sleep(max(deadline - 1_500 - System.monotonic_time(:millisecond), 0))
      {:error, "clamped: killed at the deadline"}
    end
  end

  defmodule Par do
    # Reports when it starts and finishes to the :test pid in its options.
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("par", "Run in parallel", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(%{"n" => n}, context), do: report(n, context)

    @spec report(integer(), Context.t()) :: {:ok, String.t()}
    def report(n, context) do
      test = Keyword.fetch!(context.opts, :test)
      send(test, {:started, n})
      Process.sleep(50)
      send(test, {:finished, n})
      {:ok, "done #{n}"}
    end
  end

  defmodule Seq do
    @behaviour Pea.Tool

    @impl true
    def spec(_opts), do: ToolDecl.new("seq", "Run alone", %{"type" => "object"})

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :sequential

    @impl true
    def execute(%{"n" => n}, context), do: Par.report(n, context)
  end

  defmodule Dashed do
    @behaviour Pea.Tool

    @impl true
    def spec(_opts) do
      ToolDecl.new("do-it", "Do it", %{
        "type" => "object",
        "properties" => %{"n" => %{"type" => "integer"}}
      })
    end

    @impl true
    def options, do: []

    @impl true
    def execution_mode, do: :parallel

    @impl true
    def execute(_args, _context), do: {:ok, "done"}
  end

  describe "spec/1" do
    test "gives each exclusive tool a section with its call and result" do
      description = Codemode.spec(exclusive: [Echo, Pea.Tool.Read]).description

      assert description =~
               "Tools:\nThe types below are TypeScript notation. Scripts are plain JavaScript.\n\n"

      assert description =~ """
             ### tools.echo
             Echo the arguments
             ```
             tools.echo({[key: string]: unknown})
             resolves to string
             ```\
             """

      assert description =~ "### tools.read\n"
      assert description =~ "\ntools.read({\n"
      assert description =~ "\n  path: string,\n"
      assert description =~ "resolves to {content: string, size: number, truncated: boolean}\n```"
    end

    test "gives each shared tool a line with its result" do
      description = Codemode.spec(shared: [Echo, Pea.Tool.Read], exclusive: [Fail]).description

      assert description =~
               "JavaScript.\n\n- `tools.echo(args)` takes the echo tool's arguments. Resolves to `string`.\n" <>
                 "- `tools.read(args)` takes the read tool's arguments. " <>
                 "Resolves to `{content: string, size: number, truncated: boolean}`.\n\n"

      assert description =~ "\n\n### tools.fail\nFail\n"
      refute description =~ "### tools.echo"
      refute description =~ "Echo the arguments"
    end

    test "quotes a name that isn't an identifier" do
      description = Codemode.spec(exclusive: [Dashed]).description
      assert description =~ ~s|### tools["do-it"]\nDo it\n```\ntools["do-it"]({n?: number})\n|
    end

    test "has no tools section without tools" do
      refute Codemode.spec([]).description =~ "Tools:"
    end

    test "leaves itself out of the tools" do
      description = Codemode.spec(shared: [Codemode], exclusive: [Codemode, Echo]).description
      refute description =~ "tools.codemode"
    end
  end

  describe "execute/2" do
    test "returns the output and the value", %{tmp_dir: dir} do
      events = [
        %{"output" => %{"text" => "hi"}},
        %{"done" => %{"ok" => true, "value" => %{"n" => 1}}}
      ]

      assert run(dir, [ok(events)]) == {:ok, "Script completed\nhi\n{\"n\":1}"}
    end

    test "returns a string value as it is", %{tmp_dir: dir} do
      assert run(dir, [ok([done("two")])]) == {:ok, "Script completed\ntwo"}
    end

    test "returns no value line for undefined", %{tmp_dir: dir} do
      assert run(dir, [ok([%{"done" => %{"ok" => true}}])]) ==
               {:ok, "Script completed"}
    end

    test "sends start with the code and the tools", %{tmp_dir: dir} do
      run(dir, [ok([done(nil)])], shared: [Fail], exclusive: [Echo])

      assert [_init, %{"call" => %{"method" => "start", "arg" => arg}}] = requests(dir)

      assert arg == %{
               "code" => "return 1",
               "tools" => [
                 %{"name" => "echo", "description" => "Echo the arguments"},
                 %{"name" => "fail", "description" => "Fail"}
               ]
             }
    end

    test "settles a call with the tool's data", %{tmp_dir: dir} do
      actions = [ok([call(1, "echo", %{"x" => 1})]), ok([done(nil)])]
      assert {:ok, _} = run(dir, actions, exclusive: [{Echo, color: :blue}])

      assert [_init, _start, %{"call" => %{"method" => "settle", "arg" => arg}}] = requests(dir)

      assert arg == %{
               "id" => 1,
               "ok" => true,
               "payload" => %{
                 "args" => %{"x" => 1},
                 "tool_call_id" => "c1-1",
                 "opts" => %{"color" => ":blue"}
               }
             }
    end

    test "runs a tool without its :codemode option", %{tmp_dir: dir} do
      {:ok, [{Codemode, opts}]} =
        Pea.Tool.build_list([{Echo, codemode: :only, color: :blue}], codemode: [])

      actions = [ok([call(1, "echo", %{})]), ok([done(nil)])]
      assert {:ok, _} = run(dir, actions, opts)

      assert [%{"payload" => %{"opts" => %{"color" => ":blue"} = opts}}] = settled(dir)
      assert map_size(opts) == 1
    end

    test "settles a failed call with its text", %{tmp_dir: dir} do
      run(dir, [ok([call(1, "fail", %{})]), ok([done(nil)])], exclusive: [Fail])

      assert settled(dir) == [%{"id" => 1, "ok" => false, "payload" => "fail: no"}]
    end

    @tag :capture_log
    test "settles a crashed call", %{tmp_dir: dir} do
      run(dir, [ok([call(1, "crash", %{})]), ok([done(nil)])], exclusive: [Crash])

      assert [%{"ok" => false, "payload" => "crash crashed: RuntimeError: boom"}] = settled(dir)
    end

    test "settles a call to a tool that isn't listed", %{tmp_dir: dir} do
      run(dir, [ok([call(1, "nope", %{})]), ok([done(nil)])])

      assert settled(dir) == [%{"id" => 1, "ok" => false, "payload" => "no such tool: nope"}]
    end

    test "settles a call whose arguments aren't an object", %{tmp_dir: dir} do
      run(dir, [ok([call(1, "echo", "x")]), ok([done(nil)])], exclusive: [Echo])

      assert settled(dir) == [
               %{"id" => 1, "ok" => false, "payload" => "echo: arguments must be an object"}
             ]
    end

    test "runs calls without arguments with an empty object", %{tmp_dir: dir} do
      event = %{"call" => %{"id" => 1, "name" => "echo"}}
      run(dir, [ok([event]), ok([done(nil)])], exclusive: [Echo])

      assert [%{"ok" => true, "payload" => %{"args" => %{}}}] = settled(dir)
    end

    test "overlaps parallel calls", %{tmp_dir: dir} do
      calls = [call(1, "par", %{"n" => 1}), call(2, "par", %{"n" => 2})]
      run(dir, [ok(calls), ok([]), ok([done(nil)])], exclusive: [{Par, test: self()}])

      assert [{:started, _}, {:started, _}, {:finished, _}, {:finished, _}] = reports(4)
    end

    test "runs a sequential call alone, in call order", %{tmp_dir: dir} do
      calls = [
        call(1, "seq", %{"n" => 1}),
        call(2, "par", %{"n" => 2}),
        call(3, "par", %{"n" => 3}),
        call(4, "seq", %{"n" => 4})
      ]

      actions = [ok(calls), ok([]), ok([]), ok([]), ok([done(nil)])]
      run(dir, actions, exclusive: [{Par, test: self()}, {Seq, test: self()}])

      assert [{:started, 1}, {:finished, 1}, {:started, a}, {:started, b}, _, _ | rest] =
               reports(8)

      assert Enum.sort([a, b]) == [2, 3]
      assert rest == [{:started, 4}, {:finished, 4}]
    end

    test "keeps the output of a script that throws", %{tmp_dir: dir} do
      events = [
        %{"output" => %{"text" => "hi"}},
        %{"done" => %{"ok" => false, "error" => "Error: no"}}
      ]

      assert run(dir, [ok(events)]) == {:error, "Script failed\nhi\nScript error:\nError: no"}
    end

    test "keeps the output of a script whose codemode runtime traps", %{tmp_dir: dir} do
      actions = [
        ok([%{"output" => %{"text" => "hi"}}, call(1, "echo", %{})]),
        ~s({"trap":"timeout"})
      ]

      assert run(dir, actions, exclusive: [Echo]) ==
               {:error, "Script failed\nhi\nScript error:\nthe script was stopped: timeout"}
    end

    test "returns a prelude error", %{tmp_dir: dir} do
      assert run(dir, [~s({"error":"start was already called"})]) ==
               {:error, "Script failed\nScript error:\nstart was already called"}
    end

    test "returns an error for a codemode runtime that reports nothing to wait for", %{
      tmp_dir: dir
    } do
      assert run(dir, [ok([])]) ==
               {:error,
                "Script failed\nScript error:\nthe codemode runtime reported no tool call and no result"}
    end

    test "settles a call that stops at the deadline", %{tmp_dir: dir} do
      deadline = System.monotonic_time(:millisecond) + 1_600
      actions = [ok([call(1, "clamped", %{})]), ok([done("caught")])]

      assert run(dir, actions, exclusive: [Clamped], deadline: deadline) ==
               {:ok, "Script completed\ncaught"}

      assert settled(dir) == [
               %{"id" => 1, "ok" => false, "payload" => "clamped: killed at the deadline"}
             ]
    end

    test "stops at the deadline when a call ignores it", %{tmp_dir: dir} do
      deadline = System.monotonic_time(:millisecond) + 1_100

      assert run(dir, [ok([call(1, "hang", %{})])], exclusive: [Hang], deadline: deadline) ==
               {:error,
                "Script failed\nScript error:\nthe script ran past the tool call deadline"}
    end

    test "returns the codemode runtime's start error" do
      context = context(runtime: {FakeRuntime, error: "no deno"})

      assert Codemode.execute(%{"code" => "1"}, context) == {:error, "codemode: no deno"}
    end

    test "returns an error without a codemode runtime" do
      assert Codemode.execute(%{"code" => "1"}, context([])) ==
               {:error, "codemode: no :runtime configured"}
    end
  end

  test "Pea.Tool.run/3 marks a failed script as an error", %{tmp_dir: dir} do
    events = [%{"done" => %{"ok" => false, "error" => "Error: no"}}]
    context = context(runtime: runtime(dir, [ok(events)]))

    result = Pea.Tool.run(Codemode, %{"code" => "throw 1"}, context)

    assert result.error?
    assert Pea.Message.text(result) == "Script failed\nScript error:\nError: no"
  end

  defp run(dir, actions, opts \\ []) do
    {deadline, opts} = Keyword.pop(opts, :deadline)
    context = %{context([runtime: runtime(dir, actions)] ++ opts) | deadline: deadline}

    Codemode.execute(%{"code" => "return 1"}, context)
  end

  defp context(opts), do: Context.new(root: "/app", tool_call_id: "c1", opts: opts)

  defp runtime(dir, actions), do: {FakeRuntime, log: log(dir), actions: [@init_ok | actions]}

  defp ok(events), do: JSON.encode!(%{"ok" => events})
  defp done(value), do: %{"done" => %{"ok" => true, "value" => value}}
  defp call(id, name, args), do: %{"call" => %{"id" => id, "name" => name, "args" => args}}

  defp log(dir), do: Path.join(dir, "requests.jsonl")

  defp requests(dir) do
    dir |> log() |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  defp settled(dir) do
    for %{"call" => %{"method" => "settle", "arg" => arg}} <- requests(dir), do: arg
  end

  defp reports(n) do
    for _ <- 1..n do
      receive do
        {tag, _n} = report when tag in [:started, :finished] -> report
      after
        1_000 -> flunk("missing report")
      end
    end
  end
end
