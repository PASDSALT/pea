defmodule Pea.Env.LocalTest do
  use ExUnit.Case, async: true

  alias Pea.Env
  alias Pea.Env.ConformanceTest

  doctest Pea.Env.Local

  @moduletag :tmp_dir

  # Longer than a command takes, shorter than a test should.
  @wait 2_000

  setup %{tmp_dir: tmp_dir} do
    root = Path.expand(tmp_dir)
    {:ok, env} = Env.start(Env.Local, root: root, session_id: "s1")
    {:ok, env: env, root: root}
  end

  defp collect(ref, acc \\ []) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} -> collect(ref, [acc, bytes])
      {:pea_env, ^ref, {:exit, status}} -> {status, IO.iodata_to_binary(acc)}
    after
      @wait -> flunk("no exit for #{inspect(ref)}")
    end
  end

  defp sh(env, command, cwd \\ nil) do
    {:ok, ref, _handle} = Env.run(env, command, cwd)
    collect(ref)
  end

  describe "start/2" do
    test "a root that is not a directory is refused" do
      assert Env.start(Env.Local, root: "/no/such/dir", session_id: "s1") ==
               {:error, "/no/such/dir is not a directory"}
    end

    test "runs setup once in the root", %{root: root} do
      {:ok, env} = Env.start({Env.Local, setup: "pwd > setup.txt"}, root: root, session_id: "s1")

      assert File.read!(Path.join(root, "setup.txt")) == root <> "\n"
      assert sh(env, "true") == {0, ""}
    end

    test "a failing setup returns its status and output", %{root: root} do
      assert Env.start({Env.Local, setup: "echo nope >&2; exit 7"}, root: root, session_id: "s1") ==
               {:error, "setup exited 7: nope"}
    end
  end

  describe "run/3" do
    test "merges stderr into stdout in order and reports the exit status", %{env: env} do
      assert sh(env, "echo a; echo b >&2; echo c; exit 3") == {3, "a\nb\nc\n"}
    end

    test "runs in the root, or in cwd relative to it", %{env: env, root: root} do
      File.mkdir!(Path.join(root, "sub"))

      assert sh(env, "pwd") == {0, root <> "\n"}
      assert sh(env, "pwd", "sub") == {0, Path.join(root, "sub") <> "\n"}
    end

    test "reads stdin from /dev/null", %{env: env} do
      assert sh(env, "cat") == {0, ""}
    end

    test "ends when the shell exits, while a background child runs on", %{env: env} do
      # A marker of its own: the suite runs other `sleep`s on this host.
      marker = ConformanceTest.marker()

      assert sh(env, "sleep #{marker} >/dev/null 2>&1 &\necho $!") |> elem(0) == 0
      assert {0, count} = sh(env, "pgrep -fc '^slee[p] #{marker}$'")
      assert String.trim(count) != "0"
      sh(env, "pkill -f '^slee[p] #{marker}$'")
    end

    test "a missing cwd is refused", %{env: env} do
      assert {:error, text} = Env.run(env, "true", "missing")
      assert text =~ "is not a directory"
    end
  end

  describe "kill/2" do
    test "kills the command and its process group and reports :killed", %{env: env} do
      {:ok, ref, handle} = Env.run(env, "sleep 31 >/dev/null 2>&1 &\nsleep 32")
      Process.sleep(200)

      assert Env.kill(env, handle) == :ok
      assert collect(ref) == {:killed, ""}
      assert sh(env, "pgrep -fc '^slee[p] 3[12]$'") == {1, "0\n"}
    end

    test "is :ok for a command that has exited", %{env: env} do
      {:ok, ref, handle} = Env.run(env, "true")
      assert collect(ref) == {0, ""}
      assert Env.kill(env, handle) == :ok
    end

    test "the command stops when its caller exits", %{env: env} do
      parent = self()

      caller =
        spawn(fn ->
          {:ok, _ref, _handle} = Env.run(env, "sleep 33")
          send(parent, :running)
          Process.sleep(:infinity)
        end)

      assert_receive :running, @wait
      Process.exit(caller, :kill)
      Process.sleep(200)

      assert sh(env, "pgrep -fc '^slee[p] 33$'") == {1, "0\n"}
    end
  end

  describe "files" do
    test "write creates parents and reports created or replaced", %{env: env, root: root} do
      assert Env.write(env, "a/b/c.txt", "one") == {:ok, :created}
      assert Env.write(env, "a/b/c.txt", "two") == {:ok, :replaced}
      assert File.read!(Path.join(root, "a/b/c.txt")) == "two"
    end

    test "append creates the file and parents, then adds to the end", %{env: env, root: root} do
      assert Env.append(env, "logs/run.log", "one\n") == :ok
      assert Env.append(env, "logs/run.log", ["two", "\n"]) == :ok
      assert File.read!(Path.join(root, "logs/run.log")) == "one\ntwo\n"
    end

    test "read returns all bytes, or up to max_bytes", %{env: env} do
      data = <<0, 255>> <> String.duplicate("x", 100)
      {:ok, :created} = Env.write(env, "bin", data)

      assert Env.read(env, "bin") == {:ok, data}
      assert Env.read(env, "bin", 2) == {:ok, <<0, 255>>}
      assert Env.read(env, "bin", 1_000) == {:ok, data}
    end

    test "read of an empty file with max_bytes is empty", %{env: env} do
      {:ok, :created} = Env.write(env, "empty", "")
      assert Env.read(env, "empty", 10) == {:ok, ""}
    end

    test "errors are POSIX atoms", %{env: env} do
      assert Env.read(env, "missing") == {:error, :enoent}
      assert Env.read(env, "missing", 10) == {:error, :enoent}
      assert Env.stat(env, "missing") == {:error, :enoent}
    end

    test "stat reports type and size", %{env: env, root: root} do
      {:ok, :created} = Env.write(env, "f", "12345")

      assert Env.stat(env, "f") == {:ok, %{type: :regular, size: 5}}
      assert {:ok, %{type: :directory}} = Env.stat(env, root)
    end

    test "an absolute path is used as is", %{env: env, root: root} do
      path = Path.join(root, "abs.txt")
      assert Env.write(env, path, "x") == {:ok, :created}
      assert Env.read(env, path) == {:ok, "x"}
    end
  end

  test "root/1 and stop/1", %{env: env, root: root} do
    assert Env.root(env) == root
    assert Env.stop(env) == :ok
  end
end
