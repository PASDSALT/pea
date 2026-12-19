defmodule Pea.ShellTest do
  use ExUnit.Case, async: true

  import Pea.Test.Clock

  alias Pea.Shell

  doctest Pea.Shell

  @moduletag :tmp_dir

  # Longer than a command takes, shorter than a test should.
  @wait 2_000

  setup %{tmp_dir: tmp_dir} do
    {:ok, root: Path.expand(tmp_dir)}
  end

  describe "kill/1" do
    test "kills the command and reaps the port", %{root: root} do
      Process.flag(:trap_exit, true)
      port = open("sleep 30", root)

      assert :ok = Shell.kill(port)
      assert Port.info(port) == nil
    end

    test "runs the signal function with the OS pid", %{root: root} do
      Process.flag(:trap_exit, true)
      test = self()
      port = open("sleep 30", root)
      {:os_pid, os_pid} = Port.info(port, :os_pid)

      signal = fn os_pid ->
        send(test, {:signal, os_pid})
        Shell.kill_group(os_pid)
      end

      assert :ok = Shell.kill(port, signal)
      assert_received {:signal, ^os_pid}
      assert Port.info(port) == nil
    end

    test "kills the group, and leaves nothing of the port behind", %{root: root} do
      Process.flag(:trap_exit, true)

      port = open("bash -c 'sleep 1; echo alive > grandchild.txt' &\nwait", root)

      Process.sleep(200)
      assert :ok = Shell.kill(port)

      Process.sleep(1_500)
      refute File.exists?(Path.join(root, "grandchild.txt"))

      refute_receive {^port, _message}, 50
      refute_receive {:EXIT, ^port, _reason}, 10
    end

    test "a port that already exited is :ok at once", %{root: root} do
      Process.flag(:trap_exit, true)
      port = open("true", root)

      assert_receive {^port, {:exit_status, 0}}, @wait
      :ok = Shell.drain(port)

      {outcome, ms} = timed(fn -> Shell.kill(port) end)

      assert outcome == :ok
      assert ms < Shell.grace()
    end
  end

  describe "drain/1" do
    test "receives the port exit when trapping", %{root: root} do
      Process.flag(:trap_exit, true)
      port = open("true", root)

      assert_receive {^port, {:exit_status, 0}}, @wait
      assert :ok = Shell.drain(port)

      refute_received {:EXIT, ^port, _reason}
    end

    test "returns at once when not trapping", %{root: root} do
      Process.flag(:trap_exit, false)
      port = open("true", root)

      assert_receive {^port, {:exit_status, 0}}, @wait

      {outcome, ms} = timed(fn -> Shell.drain(port) end)

      assert outcome == :ok
      assert ms < 100
    end
  end

  describe "decode/1" do
    # "😀" is <<0xF0, 0x9F, 0x98, 0x80>>.
    test "holds an incomplete sequence at every boundary of a four-byte character" do
      assert Shell.decode(<<0xF0>>) == {"", <<0xF0>>, 0}
      assert Shell.decode(<<0xF0, 0x9F>>) == {"", <<0xF0, 0x9F>>, 0}
      assert Shell.decode(<<0xF0, 0x9F, 0x98>>) == {"", <<0xF0, 0x9F, 0x98>>, 0}
      assert Shell.decode(<<0xF0, 0x9F, 0x98, 0x80>>) == {"😀", "", 0}
    end

    test "a bad byte before an incomplete tail is replaced, and the tail held" do
      assert Shell.decode(<<"a", 0x80, 0xE6, 0x97>>) == {"a�", <<0xE6, 0x97>>, 1}
    end

    test "counts one replacement per bad byte" do
      assert Shell.decode(<<0x80, 0x81, 0xFF>>) == {"���", "", 3}
    end

    test "a lead byte followed by ASCII is one bad byte" do
      assert Shell.decode(<<0xE6, "A">>) == {"�A", "", 1}
    end
  end

  describe "grace/0" do
    test "is the second the bash tool's ceiling test counts on" do
      assert Shell.grace() == 1_000
    end
  end

  defp open(command, root) do
    Port.open({:spawn_executable, System.find_executable("bash")}, [
      :binary,
      :exit_status,
      args: ["-c", command],
      cd: root
    ])
  end
end
