defmodule Pea.Env.PortTest do
  use ExUnit.Case, async: true

  alias Pea.Env.Port, as: EnvPort

  @moduletag :tmp_dir

  @wait 2_000

  setup do
    {:ok, bash: System.find_executable("bash")}
  end

  defp collect(ref, acc \\ []) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} -> collect(ref, [acc, bytes])
      {:pea_env, ^ref, {:exit, status}} -> {status, IO.iodata_to_binary(acc)}
    after
      @wait -> flunk("no exit")
    end
  end

  defp count(marker) do
    {out, _} = System.cmd("bash", ["-c", "ps -eo args | grep -c '^slee[p] #{marker}$'"])
    String.trim(out)
  end

  test "forwards output, stderr merged, and the exit status", %{bash: bash} do
    {:ok, ref, _handle} = EnvPort.run(bash, ["-c", "echo a; echo b >&2; exit 3"])
    assert collect(ref) == {3, "a\nb\n"}
  end

  test "starts in :cd", %{bash: bash, tmp_dir: tmp_dir} do
    dir = Path.expand(tmp_dir)
    {:ok, ref, _handle} = EnvPort.run(bash, ["-c", "pwd"], cd: dir)
    assert collect(ref) == {0, dir <> "\n"}
  end

  test "kill/1 kills the process group and reports :killed", %{bash: bash} do
    {:ok, ref, handle} = EnvPort.run(bash, ["-c", "sleep 41 >/dev/null 2>&1 &\nsleep 42"])
    Process.sleep(200)

    assert EnvPort.kill(handle) == :ok
    assert collect(ref) == {:killed, ""}
    assert count("4[12]") == "0"
  end

  test "kill/1 runs the :kill function with the OS pid", %{bash: bash} do
    test = self()

    kill = fn os_pid ->
      send(test, {:kill, os_pid})
      Pea.Shell.kill_group(os_pid)
    end

    {:ok, ref, handle} = EnvPort.run(bash, ["-c", "sleep 43"], kill: kill)
    :ok = EnvPort.kill(handle)

    assert_received {:kill, os_pid} when is_integer(os_pid)
    assert collect(ref) == {:killed, ""}
  end

  test "kill/1 is :ok after the exit", %{bash: bash} do
    {:ok, ref, handle} = EnvPort.run(bash, ["-c", "true"])
    assert collect(ref) == {0, ""}
    assert EnvPort.kill(handle) == :ok
  end

  test "the command stops when its caller exits", %{bash: bash} do
    parent = self()

    caller =
      spawn(fn ->
        {:ok, _ref, _handle} = EnvPort.run(bash, ["-c", "sleep 44"])
        send(parent, :running)
        Process.sleep(:infinity)
      end)

    assert_receive :running, @wait
    Process.exit(caller, :kill)
    Process.sleep(200)

    assert count("44") == "0"
  end

  test "an executable that can't start is an error" do
    assert {:error, text} = EnvPort.run("/no/such/exe", [])
    assert text =~ "/no/such/exe did not start"
  end
end
