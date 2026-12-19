defmodule Pea.Env.ConformanceTest do
  @moduledoc """
  Asserts the `Pea.Env` contract against one driver, as an ExUnit suite.

      defmodule MyDriverTest do
        use ExUnit.Case, async: true

        use Pea.Env.ConformanceTest,
          env: {MyDriver, network: false},
          leftovers: fn -> MyDriver.list_holders() end
      end

  Each test starts an env of its own. `:root` is a fresh directory in the test's
  `:tmp_dir`. Commands and checks run inside the env, so the suite works for a
  driver whose files are not on the host.

  ## Options

    * `:env` - required. A `t:Pea.Env.spec/0`.
    * `:isolated` - whether the env hides the BEAM's environment variables.
      Defaults to `true`. `false` leaves out the test for it.
    * `:leftovers` - a zero-arity function that lists what the driver has made
      outside the env. Defaults to `fn -> [] end`.

  ## Tests

    * The behaviour is declared and every callback is exported.
    * Commands run in the root, or in a directory relative to it. The exit status
      passes through. stderr is merged into stdout in order. stdin is at EOF.
    * A file in `/tmp` lasts from one command to the next.
    * A process started with `&` outlives its command. The next command sees it in
      `ps` and stops it with `pkill`.
    * `kill/2` stops a command and its process group, and the caller receives
      `{:exit, :killed}`. A process started under `setsid` keeps running.
      `kill/2` is `:ok` for a command that has exited.
    * A command doesn't wait on another one that is running.
    * `write/3`, `append/3`, `read/3` and `stat/2` round-trip bytes, create missing
      parents and report POSIX errors. Commands see what they wrote, in the root
      and in `/tmp`, and they see what commands wrote.
    * With `c:Pea.Env.handoff/3`, a command's later messages go to the new process.
    * `:setup` runs once. A failing setup fails the start.
    * With `isolated: true`, a variable set with `System.put_env/2` is absent.
    * After `stop/1`, `:leftovers` lists what it listed before the test.
  """

  import ExUnit.Assertions

  alias Pea.Env

  # milliseconds one command may run before the suite kills it
  @wait 10_000

  # milliseconds a background process gets to start or stop
  @settle 5_000

  @canary "PEA_ENV_CONFORMANCE_CANARY"

  @doc false
  defmacro __using__(opts) do
    env =
      case Keyword.fetch(opts, :env) do
        {:ok, env} ->
          env

        :error ->
          raise ArgumentError,
                "use Pea.Env.ConformanceTest expects :env, a spec for a module " <>
                  "implementing Pea.Env, e.g. env: {MyDriver, []}"
      end

    isolated? = Keyword.get(opts, :isolated, true)
    leftovers = Keyword.get(opts, :leftovers, quote(do: fn -> [] end))

    quote do
      defp __conformance_spec__, do: unquote(env)
      defp __conformance_leftovers__, do: unquote(leftovers)

      defp __conformance_start__(ctx, extra \\ []) do
        unquote(__MODULE__).start!(__conformance_spec__(), ctx.root, extra)
      end

      describe "conformance: the behaviour" do
        test "declares @behaviour Pea.Env and exports every callback" do
          {module, _opts} = unquote(__MODULE__).split(__conformance_spec__())
          Code.ensure_loaded!(module)

          assert unquote(Env) in (module.module_info(:attributes)[:behaviour] || []),
                 "#{inspect(module)} does not declare @behaviour Pea.Env"

          for {name, arity} <- unquote(Env).behaviour_info(:callbacks) do
            assert function_exported?(module, name, arity),
                   "#{inspect(module)} is missing #{name}/#{arity}"
          end
        end
      end

      describe "conformance: commands" do
        @describetag :tmp_dir
        setup {unquote(__MODULE__), :root}

        test "run in the root, or in a directory relative to it", ctx do
          env = __conformance_start__(ctx)
          root = Env.root(env)

          assert unquote(__MODULE__).sh(env, "pwd") == {0, root <> "\n"}
          assert {0, _} = unquote(__MODULE__).sh(env, "mkdir -p sub")
          assert unquote(__MODULE__).sh(env, "pwd", "sub") == {0, Path.join(root, "sub") <> "\n"}
        end

        test "the exit status passes through", ctx do
          env = __conformance_start__(ctx)

          assert {7, _} = unquote(__MODULE__).sh(env, "exit 7")
        end

        test "stderr is merged into stdout in order", ctx do
          env = __conformance_start__(ctx)

          assert unquote(__MODULE__).sh(env, "echo a; echo b >&2; echo c") == {0, "a\nb\nc\n"}
        end

        test "stdin is at end of file", ctx do
          env = __conformance_start__(ctx)

          assert unquote(__MODULE__).sh(env, "cat") == {0, ""}
        end

        test "a file in /tmp lasts from one command to the next", ctx do
          env = __conformance_start__(ctx)
          path = "/tmp/pea-conformance-#{unquote(__MODULE__).marker()}"

          assert {0, ""} = unquote(__MODULE__).sh(env, "echo kept > #{path}")
          assert unquote(__MODULE__).sh(env, "cat #{path}") == {0, "kept\n"}
        end

        test "a process started with & outlives its command and the next one reaches it",
             ctx do
          env = __conformance_start__(ctx)
          marker = unquote(__MODULE__).marker()

          assert {0, ""} =
                   unquote(__MODULE__).sh(env, "sleep #{marker} >/dev/null 2>&1 &")

          unquote(__MODULE__).await_count(env, marker, 1)
          assert {0, _} = unquote(__MODULE__).sh(env, "pkill -f '^slee[p] #{marker}$'")
          unquote(__MODULE__).await_count(env, marker, 0)
        end

        test "a command doesn't wait on a running one", ctx do
          env = __conformance_start__(ctx)
          {:ok, ref, handle} = Env.run(env, "sleep 30")

          {micros, result} = :timer.tc(fn -> unquote(__MODULE__).sh(env, "echo quick") end)

          assert result == {0, "quick\n"}
          assert micros < 3_000_000
          :ok = Env.kill(env, handle)
          unquote(__MODULE__).await_exit(ref)
        end
      end

      describe "conformance: kill" do
        @describetag :tmp_dir
        setup {unquote(__MODULE__), :root}

        test "stops a command and its process group, reporting :killed", ctx do
          env = __conformance_start__(ctx)
          marker = unquote(__MODULE__).marker()

          {:ok, ref, handle} =
            Env.run(env, "sleep #{marker} >/dev/null 2>&1 &\nsleep #{marker}")

          unquote(__MODULE__).await_count(env, marker, 2)
          assert Env.kill(env, handle) == :ok
          assert unquote(__MODULE__).await_exit(ref) == :killed
          unquote(__MODULE__).await_count(env, marker, 0)
        end

        test "a process started under setsid keeps running", ctx do
          env = __conformance_start__(ctx)
          marker = unquote(__MODULE__).marker()

          {:ok, ref, handle} =
            Env.run(env, "setsid sleep #{marker} >/dev/null 2>&1 </dev/null &\nsleep 30")

          unquote(__MODULE__).await_count(env, marker, 1)
          :ok = Env.kill(env, handle)
          assert unquote(__MODULE__).await_exit(ref) == :killed
          unquote(__MODULE__).await_count(env, marker, 1)
          unquote(__MODULE__).sh(env, "pkill -f '^slee[p] #{marker}$'")
        end

        test "handoff/3 sends a command's later messages to another process", ctx do
          env = __conformance_start__(ctx)

          if Env.handoff?(env) do
            {:ok, ref, handle} = Env.run(env, "echo one; sleep 1; echo two")
            test = self()

            other =
              spawn_link(fn ->
                send(test, {:other, unquote(__MODULE__).await_output(ref)})
              end)

            assert_receive {:pea_env, ^ref, {:data, "one\n"}}, 10_000
            assert Env.handoff(env, handle, other) == :ok
            assert_receive {:other, {0, "two\n"}}, 10_000
            refute_received {:pea_env, ^ref, _}
          end
        end

        test "is :ok for a command that has exited", ctx do
          env = __conformance_start__(ctx)
          {:ok, ref, handle} = Env.run(env, "true")

          assert unquote(__MODULE__).await_exit(ref) == 0
          assert Env.kill(env, handle) == :ok
        end
      end

      describe "conformance: files" do
        @describetag :tmp_dir
        setup {unquote(__MODULE__), :root}

        test "write, append and read round-trip bytes and create parents", ctx do
          env = __conformance_start__(ctx)
          data = :crypto.strong_rand_bytes(200_000) <> <<0, 255, 10, 13>>

          assert Env.write(env, "deep/new/bin", data) == {:ok, :created}
          assert Env.read(env, "deep/new/bin") == {:ok, data}
          assert Env.read(env, "deep/new/bin", 3) == {:ok, binary_part(data, 0, 3)}
          assert Env.stat(env, "deep/new/bin") == {:ok, %{type: :regular, size: byte_size(data)}}

          assert Env.write(env, "deep/new/bin", "x") == {:ok, :replaced}
          assert Env.append(env, "logs/run.log", "one\n") == :ok
          assert Env.append(env, "logs/run.log", "two\n") == :ok
          assert Env.read(env, "logs/run.log") == {:ok, "one\ntwo\n"}
        end

        test "report POSIX errors and directories", ctx do
          env = __conformance_start__(ctx)

          assert Env.read(env, "missing") == {:error, :enoent}
          assert Env.read(env, "missing", 10) == {:error, :enoent}
          assert Env.stat(env, "missing") == {:error, :enoent}
          assert {:ok, %{type: :directory}} = Env.stat(env, Env.root(env))
        end

        test "commands see what was written, in the root and in /tmp", ctx do
          env = __conformance_start__(ctx)
          tmp = "/tmp/pea-conformance-#{unquote(__MODULE__).marker()}/note"

          {:ok, :created} = Env.write(env, "note", "in root\n")
          {:ok, :created} = Env.write(env, tmp, "in tmp\n")

          assert unquote(__MODULE__).sh(env, "cat note") == {0, "in root\n"}
          assert unquote(__MODULE__).sh(env, "cat #{tmp}") == {0, "in tmp\n"}
        end

        test "reads see what commands wrote, in the root and in /tmp", ctx do
          env = __conformance_start__(ctx)
          tmp = "/tmp/pea-conformance-#{unquote(__MODULE__).marker()}"

          assert {0, ""} = unquote(__MODULE__).sh(env, "echo from bash > made; echo t > #{tmp}")

          assert Env.read(env, "made") == {:ok, "from bash\n"}
          assert Env.read(env, tmp) == {:ok, "t\n"}
        end
      end

      describe "conformance: start and stop" do
        @describetag :tmp_dir
        setup {unquote(__MODULE__), :root}

        test "setup runs once", ctx do
          path = "/tmp/pea-conformance-#{unquote(__MODULE__).marker()}"
          env = __conformance_start__(ctx, setup: "echo ran >> #{path}")

          assert {0, _} = unquote(__MODULE__).sh(env, "true")
          assert unquote(__MODULE__).sh(env, "cat #{path}") == {0, "ran\n"}
        end

        test "a failing setup fails the start", ctx do
          {module, opts} = unquote(__MODULE__).split(__conformance_spec__())
          spec = {module, Keyword.put(opts, :setup, "echo nope; exit 7")}

          assert {:error, text} =
                   Env.start(spec, root: ctx.root, session_id: unquote(__MODULE__).session_id())

          assert text =~ "7"
        end

        test "stop leaves nothing behind", ctx do
          before = __conformance_leftovers__().()
          env = __conformance_start__(ctx)

          assert {0, _} = unquote(__MODULE__).sh(env, "sleep 3 >/dev/null 2>&1 &")
          assert Env.stop(env) == :ok
          assert Enum.sort(__conformance_leftovers__().()) == Enum.sort(before)
        end
      end

      if unquote(isolated?) do
        describe "conformance: isolation" do
          @describetag :tmp_dir
          setup {unquote(__MODULE__), :root}

          test "the BEAM's environment variables are absent", ctx do
            unquote(__MODULE__).put_canary()
            env = __conformance_start__(ctx)

            assert unquote(__MODULE__).sh(env, "echo ${#{unquote(@canary)}:-absent}") ==
                     {0, "absent\n"}
          end
        end
      end
    end
  end

  @doc "Makes a fresh `:root` directory in the test's `:tmp_dir`."
  @spec root(map()) :: map()
  def root(%{tmp_dir: tmp_dir}) do
    root = Path.join(Path.expand(tmp_dir), "root")
    File.mkdir_p!(root)

    %{root: root}
  end

  @doc "Returns a spec as `{module, opts}`."
  @spec split(Env.spec()) :: {module(), keyword()}
  def split({module, opts}) when is_atom(module) and is_list(opts), do: {module, opts}
  def split(module) when is_atom(module), do: {module, []}

  @doc """
  Starts an env over `root` with `extra` merged into the spec's options.

  Stops it when the test exits.
  """
  @spec start!(Env.spec(), Path.t(), keyword()) :: Env.t()
  def start!(spec, root, extra) do
    {module, opts} = split(spec)

    case Env.start({module, Keyword.merge(opts, extra)}, root: root, session_id: session_id()) do
      {:ok, env} ->
        ExUnit.Callbacks.on_exit(fn -> Env.stop(env) end)
        env

      {:error, text} ->
        flunk("#{inspect(module)} did not start: #{text}")
    end
  end

  @doc "Returns a fresh session id."
  @spec session_id() :: String.t()
  def session_id, do: "conformance-#{System.unique_integer([:positive])}"

  @doc """
  Runs `command` in `env` and returns its exit status and output.

  Kills the command and fails the test after #{@wait} ms.
  """
  @spec sh(Env.t(), String.t(), Path.t() | nil) :: {Env.status(), binary()}
  def sh(env, command, cwd \\ nil) do
    case Env.run(env, command, cwd) do
      {:ok, ref, handle} -> collect(env, ref, handle, [], command)
      {:error, text} -> flunk("#{inspect(command)} did not run: #{text}")
    end
  end

  defp collect(env, ref, handle, acc, command) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} -> collect(env, ref, handle, [acc, bytes], command)
      {:pea_env, ^ref, {:exit, status}} -> {status, IO.iodata_to_binary(acc)}
    after
      @wait ->
        Env.kill(env, handle)
        flunk("#{inspect(command)} did not exit within #{@wait} ms")
    end
  end

  @doc """
  Waits for the exit of the command `ref` names and returns its status.

  Discards its output. Fails the test after #{@wait} ms.
  """
  @spec await_exit(reference()) :: Env.status()
  def await_exit(ref) do
    receive do
      {:pea_env, ^ref, {:data, _bytes}} -> await_exit(ref)
      {:pea_env, ^ref, {:exit, status}} -> status
    after
      @wait -> flunk("no exit within #{@wait} ms")
    end
  end

  @doc """
  Collects the output and exit of the command `ref` names, in the calling process.

  Fails the test after #{@wait} ms.
  """
  @spec await_output(reference(), iodata()) :: {Env.status(), binary()}
  def await_output(ref, acc \\ []) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} -> await_output(ref, [acc, bytes])
      {:pea_env, ^ref, {:exit, status}} -> {status, IO.iodata_to_binary(acc)}
    after
      @wait -> flunk("no exit within #{@wait} ms")
    end
  end

  @doc "Returns a fresh argument for `sleep` that no other process uses."
  @spec marker() :: String.t()
  def marker, do: "3#{rem(System.unique_integer([:positive]), 1000)}.#{:rand.uniform(999_999)}"

  @doc """
  Waits until exactly `count` processes in `env` run `sleep marker`.

  Fails the test after #{@settle} ms.
  """
  @spec await_count(Env.t(), String.t(), non_neg_integer()) :: :ok
  def await_count(env, marker, count) do
    await_count(env, marker, count, System.monotonic_time(:millisecond) + @settle)
  end

  defp await_count(env, marker, count, deadline) do
    {_status, out} = sh(env, "ps -eo args | grep -c '^slee[p] #{marker}$'")
    found = out |> String.trim() |> String.to_integer()

    cond do
      found == count ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("expected #{count} process(es) running sleep #{marker}, found #{found}")

      true ->
        Process.sleep(50)
        await_count(env, marker, count, deadline)
    end
  end

  @doc "Sets the variable the isolation test looks for."
  @spec put_canary() :: :ok
  def put_canary, do: System.put_env(@canary, "leaked")
end
