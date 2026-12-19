defmodule Pea.Codemode.ConformanceTest do
  @moduledoc """
  Asserts [runtime protocol v1](codemode-runtime-protocol.md) against one
  codemode runtime, as an ExUnit suite.

      defmodule MyRuntimeTest do
        use ExUnit.Case, async: true

        use Pea.Codemode.ConformanceTest, runtime: MyRuntime
      end

  ## Options

    * `:runtime` - required. A `t:Pea.Codemode.Client.runtime/0`, such as
      `MyRuntime` or `{MyRuntime, executable: "/opt/my-runtime"}`.

  ## Tests

    * `init` returns protocol 1 and an engine string.
    * A call returns what `flush()` returned, after the job queue runs.
    * A method that throws or doesn't exist is an error. The runtime keeps running.
    * Invalid requests, a call before `init`, an incomplete `init`, a second
      `init`, and a request with both keys are errors.
    * A prelude that throws or doesn't parse is a trap.
    * A request past `timeout_ms` is a `"timeout"` trap, `init` included.
    * Going past `memory_mb` and deep recursion are a catchable error or a trap.
    * Scripts see no `console`, timers, `fetch`, `require`, or `WebAssembly`.
    * The runtime exits with status 0 when stdin closes, and non-zero after a trap.
    * `Pea.Tool.Codemode` runs scripts that call `Pea.Tool.Read` and
      `Pea.Tool.Bash` with the real prelude.

  The suite starts each runtime with a port of its own, outside `Pea.Codemode.Client`.
  """

  alias Pea.Codemode.Client
  alias Pea.Tool.Codemode
  alias Pea.Tool.Context

  # The prelude for the protocol tests. echo queues its argument for flush/0.
  @prelude """
  ({
    out: [],
    echo(json) { this.out.push(JSON.parse(json)); },
    later(json) { Promise.resolve(JSON.parse(json)).then((v) => this.out.push(v)); },
    boom(json) { throw new TypeError("no " + json); },
    spin() { for (;;) {} },
    recurse() {
      const f = () => f();
      try { f(); } catch (e) { this.out.push(e.name); }
    },
    hog() {
      const chunks = [];
      try { for (;;) chunks.push(new Array(1 << 20).fill(1)); }
      catch (e) { this.out.push(String(e)); }
    },
    globals() {
      this.out.push([
        "console", "setTimeout", "setInterval", "queueMicrotask", "fetch",
        "require", "process", "Deno", "WebAssembly"
      ].filter((name) => name in globalThis));
    },
    flush() { const s = JSON.stringify(this.out); this.out = []; return s; }
  })
  """

  # milliseconds to wait for one response line
  @wait 5_000

  @doc false
  defmacro __using__(opts) do
    runtime =
      case Keyword.fetch(opts, :runtime) do
        {:ok, runtime} ->
          runtime

        :error ->
          raise ArgumentError,
                "use Pea.Codemode.ConformanceTest expects :runtime, a module implementing " <>
                  "Pea.Codemode.Runtime or {module, opts}, e.g. runtime: MyRuntime"
      end

    quote do
      @conformance_runtime unquote(runtime)

      describe "conformance: init" do
        test "returns protocol 1 and an engine" do
          port = unquote(__MODULE__).open(@conformance_runtime)

          assert %{"ok" => %{"protocol" => 1, "engine" => engine}} =
                   unquote(__MODULE__).send_init(port)

          assert is_binary(engine) and engine != ""
        end

        test "a prelude that doesn't parse is a trap" do
          port = unquote(__MODULE__).open(@conformance_runtime)

          assert %{"trap" => text} = unquote(__MODULE__).send_init(port, prelude: "(")
          assert is_binary(text)
          assert_receive {^port, {:exit_status, status}} when status != 0, 5_000
        end

        test "a prelude that throws is a trap" do
          port = unquote(__MODULE__).open(@conformance_runtime)

          assert %{"trap" => _} =
                   unquote(__MODULE__).send_init(port, prelude: "throw new Error('no')")

          assert_receive {^port, {:exit_status, status}} when status != 0, 5_000
        end

        test "a prelude past timeout_ms is a timeout trap" do
          port = unquote(__MODULE__).open(@conformance_runtime, timeout_ms: 200)

          assert unquote(__MODULE__).send_init(port, prelude: "for (;;) {}", timeout_ms: 200) ==
                   %{"trap" => "timeout"}

          assert_receive {^port, {:exit_status, status}} when status != 0, 5_000
        end
      end

      describe "conformance: call" do
        setup do
          port = unquote(__MODULE__).open(@conformance_runtime)
          %{"ok" => _} = unquote(__MODULE__).send_init(port)
          %{port: port}
        end

        test "returns what flush returned", %{port: port} do
          assert unquote(__MODULE__).send_call(port, "echo", %{"a" => [1, "é"]}) ==
                   %{"ok" => [%{"a" => [1, "é"]}]}

          assert unquote(__MODULE__).send_call(port, "echo", nil) == %{"ok" => [nil]}
        end

        test "a missing arg is null", %{port: port} do
          assert unquote(__MODULE__).send_request(port, %{"call" => %{"method" => "echo"}}) ==
                   %{"ok" => [nil]}
        end

        test "runs the job queue before flush", %{port: port} do
          assert unquote(__MODULE__).send_call(port, "later", 2) == %{"ok" => [2]}
        end

        test "a method that throws is an error and the runtime keeps running", %{port: port} do
          assert %{"error" => "TypeError: no \"x\"" <> _stack} =
                   unquote(__MODULE__).send_call(port, "boom", "x")

          assert unquote(__MODULE__).send_call(port, "echo", 3) == %{"ok" => [3]}
        end

        test "a method that doesn't exist is an error", %{port: port} do
          assert %{"error" => text} = unquote(__MODULE__).send_call(port, "missing", nil)
          assert is_binary(text)
          assert unquote(__MODULE__).send_call(port, "echo", 4) == %{"ok" => [4]}
        end

        test "a call past timeout_ms is a timeout trap" do
          port = unquote(__MODULE__).open(@conformance_runtime, timeout_ms: 200)
          %{"ok" => _} = unquote(__MODULE__).send_init(port, timeout_ms: 200)

          assert unquote(__MODULE__).send_call(port, "spin", nil) == %{"trap" => "timeout"}
          assert_receive {^port, {:exit_status, status}} when status != 0, 5_000
        end

        test "deep recursion is a catchable RangeError or a trap", %{port: port} do
          case unquote(__MODULE__).send_call(port, "recurse", nil) do
            %{"ok" => ["RangeError"]} ->
              assert unquote(__MODULE__).send_call(port, "echo", 5) == %{"ok" => [5]}

            %{"trap" => _} ->
              assert_receive {^port, {:exit_status, status}} when status != 0, 5_000
          end
        end

        test "going past memory_mb is a catchable error, a trap, or an exit" do
          port = unquote(__MODULE__).open(@conformance_runtime, memory_mb: 32)
          %{"ok" => _} = unquote(__MODULE__).send_init(port, memory_mb: 32)

          case unquote(__MODULE__).send_call(port, "hog", nil) do
            %{"ok" => [message]} ->
              assert is_binary(message)
              assert unquote(__MODULE__).send_call(port, "echo", 6) == %{"ok" => [6]}

            %{"trap" => _} ->
              assert_receive {^port, {:exit_status, status}} when status != 0, 5_000

            {:exit, status} ->
              assert status != 0
          end
        end

        test "exposes only ECMAScript globals", %{port: port} do
          assert unquote(__MODULE__).send_call(port, "globals", nil) == %{"ok" => [[]]}
        end
      end

      describe "conformance: invalid requests" do
        setup do
          %{port: unquote(__MODULE__).open(@conformance_runtime)}
        end

        test "a line that isn't JSON is an error", %{port: port} do
          assert %{"error" => _} = unquote(__MODULE__).send_line(port, "not json")
          assert %{"ok" => _} = unquote(__MODULE__).send_init(port)
        end

        test "a call before init is an error", %{port: port} do
          assert %{"error" => _} = unquote(__MODULE__).send_call(port, "echo", 1)
          assert %{"ok" => _} = unquote(__MODULE__).send_init(port)
        end

        test "an init missing a limit is an error, then a full init works", %{port: port} do
          init = %{"init" => %{"prelude" => unquote(__MODULE__).prelude()}}

          assert %{"error" => _} = unquote(__MODULE__).send_request(port, init)
          assert %{"ok" => %{"protocol" => 1}} = unquote(__MODULE__).send_init(port)
        end

        test "a second init is an error", %{port: port} do
          assert %{"ok" => _} = unquote(__MODULE__).send_init(port)
          assert %{"error" => _} = unquote(__MODULE__).send_init(port)
          assert unquote(__MODULE__).send_call(port, "echo", 7) == %{"ok" => [7]}
        end

        test "a request with both keys is an error", %{port: port} do
          request = %{
            "init" => unquote(__MODULE__).init([]),
            "call" => %{"method" => "echo", "arg" => 1}
          }

          assert %{"error" => _} = unquote(__MODULE__).send_request(port, request)
        end
      end

      describe "conformance: exit" do
        @describetag :tmp_dir

        test "exits with status 0 when stdin closes", %{tmp_dir: dir} do
          assert unquote(__MODULE__).run_to_eof(@conformance_runtime, dir) ==
                   {:ok, 0}
        end
      end

      describe "conformance: the codemode tool" do
        @describetag :tmp_dir

        setup %{tmp_dir: dir} do
          File.write!(Path.join(dir, "a.txt"), "alpha\n")
          File.write!(Path.join(dir, "b.txt"), "beta\n")
          :ok
        end

        test "returns output and the value", %{tmp_dir: dir} do
          code = ~S"""
          const {content} = await tools.read({path: "a.txt"})
          console.log(content.trim())
          console.log("n =", 1, {x: [2]})
          return {done: true}
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code) ==
                   {:ok, ~s(Script completed\nalpha\nn = 1 {"x":[2]}\n{"done":true})}
        end

        test "runs parallel calls and keeps their order", %{tmp_dir: dir} do
          code = ~S"""
          const paths = ["a.txt", "b.txt", "a.txt"]
          const files = await Promise.all(paths.map((path) => tools.read({path})))
          return files.map((file) => file.content.trim()).join(",")
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code) ==
                   {:ok, "Script completed\nalpha,beta,alpha"}
        end

        test "runs sequential calls one at a time, in call order", %{tmp_dir: dir} do
          code = ~S"""
          await Promise.all([
            tools.bash({command: "sleep 0.2; echo first >> log"}),
            tools.bash({command: "echo second >> log"}),
          ])
          return (await tools.read({path: "log"})).content
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code) ==
                   {:ok, "Script completed\nfirst\nsecond\n"}
        end

        test "returns bash's output and exit code as data", %{tmp_dir: dir} do
          code = ~S"""
          const {output, exit_code} = await tools.bash({command: "echo boom; exit 3"})
          return [output, exit_code]
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code) ==
                   {:ok, ~s(Script completed\n["boom\\n",3])}
        end

        test "rejects a failed call with its text", %{tmp_dir: dir} do
          code = ~S"""
          try {
            await tools.read({path: "missing.txt"})
          } catch (error) {
            return error.message
          }
          """

          assert {:ok, "Script completed\nread: " <> message} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code)

          assert message =~ "missing.txt"
        end

        test "rejects a call with invalid arguments", %{tmp_dir: dir} do
          code = ~S"""
          try {
            await tools.read({})
          } catch (error) {
            return error.message
          }
          """

          assert {:ok, "Script completed\n" <> message} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code)

          assert message =~ "path"
        end

        test "fails with the error of an uncaught rejection", %{tmp_dir: dir} do
          code = ~S"""
          console.log("before")
          await tools.read({path: "missing.txt"})
          console.log("after")
          """

          assert {:error, "Script failed\nbefore\nScript error:\nError: read: " <> rest} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code)

          assert rest =~ "missing.txt"
          refute rest =~ "after"
        end

        test "keeps the script's frames and drops the prelude's", %{tmp_dir: dir} do
          code = ~S"""
          function inner() { null.x }
          inner()
          """

          assert {:error, "Script failed\nScript error:\nTypeError: " <> text} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code)

          [_message | frames] = String.split(text, "\n")
          assert [inner | _] = frames
          assert inner =~ "inner"
          refute text =~ "prelude"
        end

        test "throws for a tool that isn't listed", %{tmp_dir: dir} do
          assert {:error,
                  "Script failed\nScript error:\nTypeError: tools.write does not exist. " <> _} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, "await tools.write({})")
        end

        test "fails a stalled script", %{tmp_dir: dir} do
          assert {:error,
                  "Script failed\nScript error:\nError: The script is waiting on a promise " <>
                    "that can never settle." <> _} =
                   unquote(__MODULE__).run(
                     @conformance_runtime,
                     dir,
                     "await new Promise(() => {})"
                   )
        end

        test "ends at exit()", %{tmp_dir: dir} do
          code = ~S"""
          await tools.read({path: "a.txt"})
          console.log("before")
          exit()
          console.log("after")
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code) ==
                   {:ok, "Script completed\nbefore"}
        end

        test "drops calls left running at exit()", %{tmp_dir: dir} do
          code = ~S"""
          tools.bash({command: "sleep 5"})
          console.log("leaving")
          exit()
          """

          {elapsed, result} =
            :timer.tc(
              fn -> unquote(__MODULE__).run(@conformance_runtime, dir, code) end,
              :millisecond
            )

          assert result == {:ok, "Script completed\nleaving"}
          assert elapsed < 2_000
        end

        test "stops a script past timeout_ms", %{tmp_dir: dir} do
          assert unquote(__MODULE__).run(@conformance_runtime, dir, "for (;;) {}",
                   timeout_ms: 200
                 ) ==
                   {:error, "Script failed\nScript error:\nthe script was stopped: timeout"}
        end

        test "keeps the output of requests before the one that times out", %{tmp_dir: dir} do
          code = ~S"""
          console.log("kept")
          await tools.read({path: "a.txt"})
          console.log("lost")
          for (;;) {}
          """

          assert unquote(__MODULE__).run(@conformance_runtime, dir, code, timeout_ms: 200) ==
                   {:error, "Script failed\nkept\nScript error:\nthe script was stopped: timeout"}
        end

        test "fails a script past memory_mb", %{tmp_dir: dir} do
          code = ~S"""
          const chunks = []
          for (;;) chunks.push(new Array(1 << 20).fill(1))
          """

          assert {:error, "Script failed\n" <> _} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code, memory_mb: 16)
        end

        test "clamps nested calls to the context's deadline", %{tmp_dir: dir} do
          deadline = System.monotonic_time(:millisecond) + 1_500

          code = ~S"""
          try {
            await tools.bash({command: "sleep 5"})
          } catch (error) {
            return error.message
          }
          """

          assert {:ok, "Script completed\nbash: killed after " <> _} =
                   unquote(__MODULE__).run(@conformance_runtime, dir, code, deadline: deadline)
        end
      end
    end
  end

  @doc false
  @spec prelude() :: String.t()
  def prelude, do: @prelude

  @doc false
  @spec init(keyword()) :: map()
  def init(opts) do
    %{
      "prelude" => Keyword.get(opts, :prelude, @prelude),
      "timeout_ms" => Keyword.get(opts, :timeout_ms, 1_000),
      "memory_mb" => Keyword.get(opts, :memory_mb, 64)
    }
  end

  # Starts the runtime. opts are the init limits, which command/1 gets too.
  @doc false
  @spec open(Client.runtime(), keyword()) :: port()
  def open(runtime, opts \\ []) do
    {executable, args} = command(runtime, opts)

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      args: args,
      line: 1_048_576
    ])
  end

  @doc false
  @spec send_init(port(), keyword()) :: map() | {:exit, integer()}
  def send_init(port, opts \\ []), do: send_request(port, %{"init" => init(opts)})

  @doc false
  @spec send_call(port(), String.t(), term()) :: map() | {:exit, integer()}
  def send_call(port, method, arg),
    do: send_request(port, %{"call" => %{"method" => method, "arg" => arg}})

  @doc false
  @spec send_request(port(), map()) :: map() | {:exit, integer()}
  def send_request(port, request), do: send_line(port, JSON.encode!(request))

  # Returns {:exit, status} for a runtime that exits without a response.
  @doc false
  @spec send_line(port(), String.t()) :: map() | {:exit, integer()}
  def send_line(port, line) do
    Port.command(port, [line, ?\n])

    receive do
      {^port, {:data, {:eol, response}}} -> JSON.decode!(response)
      {^port, {:exit_status, status}} -> {:exit, status}
    after
      @wait -> ExUnit.Assertions.flunk("no response to #{line}")
    end
  end

  # Runs the runtime with stdin from a file holding one init line, then reports
  # its exit status. The file's end closes stdin.
  @doc false
  @spec run_to_eof(Client.runtime(), Path.t()) ::
          {:ok, integer()} | :no_status | :timeout
  def run_to_eof(runtime, dir) do
    {executable, args} = command(runtime, [])
    input = Path.join(dir, "init.jsonl")
    File.write!(input, [JSON.encode!(%{"init" => init([])}), ?\n])

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", ~S("$0" "$@" < "$INPUT"; echo "exit $?"), executable | args],
        env: [{~c"INPUT", String.to_charlist(input)}],
        line: 1_048_576
      ])

    receive_exit(port)
  end

  defp receive_exit(port) do
    receive do
      {^port, {:data, {:eol, "exit " <> status}}} -> {:ok, String.to_integer(status)}
      {^port, {:data, {:eol, _response}}} -> receive_exit(port)
      {^port, {:exit_status, _}} -> :no_status
    after
      @wait -> :timeout
    end
  end

  @doc false
  @spec run(Client.runtime(), Path.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def run(runtime, dir, code, opts \\ []) do
    {deadline, opts} = Keyword.pop(opts, :deadline)

    opts = [runtime: runtime, exclusive: [Pea.Tool.Read, Pea.Tool.Bash]] ++ opts
    context = %{Context.new(root: dir, tool_call_id: "c1", opts: opts) | deadline: deadline}

    Codemode.execute(%{"code" => code}, context)
  end

  defp command(runtime, init_opts) do
    {module, opts} =
      case runtime do
        {module, opts} -> {module, opts}
        module -> {module, []}
      end

    %{"timeout_ms" => timeout_ms, "memory_mb" => memory_mb} = init(init_opts)
    opts = Keyword.merge(opts, timeout_ms: timeout_ms, memory_mb: memory_mb)

    case module.command(opts) do
      {:ok, command} -> command
      {:error, text} -> ExUnit.Assertions.flunk("#{inspect(module)}.command/1: #{text}")
    end
  end
end
