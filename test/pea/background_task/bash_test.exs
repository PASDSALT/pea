defmodule Pea.BackgroundTask.BashTest do
  use ExUnit.Case, async: true

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.ConformanceTest
  alias Pea.Content
  alias Pea.Test.Env, as: TestEnv

  doctest Pea.BackgroundTask.Bash

  use Pea.BackgroundTask.ConformanceTest, task: Pea.BackgroundTask.Bash, arg: "sleep 30"

  @moduletag :tmp_dir

  # Longer than the wrapper suite's waits: a command runs, and its output is flushed on a
  # timer.
  @wait 2_000

  describe "output" do
    test "reaches the session as it is printed, and the ring keeps it" do
      command = "echo one; sleep 0.3; echo two; sleep 30"
      {:ok, pid} = ConformanceTest.start(Pea.BackgroundTask.Bash, command)

      assert_receive {:pea_task, "t1", {:log, "one\n"}}, @wait
      assert_receive {:pea_task, "t1", {:log, "two\n"}}, @wait
      assert {:ok, "one\ntwo\n"} = BackgroundTask.action(pid, "logs", %{})
      assert {:ok, %{kind: "bash", summary: ^command}} = BackgroundTask.describe(pid)
    end

    test "a progress interval sets how long output is held" do
      command = "echo one; sleep 0.3; echo two; sleep 30"

      {:ok, _pid} =
        ConformanceTest.start(Pea.BackgroundTask.Bash, {command, progress_interval: 1_000})

      assert_receive {:pea_task, "t1", {:log, "one\ntwo\n"}}, @wait
    end

    test "stderr is interleaved, and the command runs in the root", %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      File.write!(Path.join(root, "here.txt"), "")

      {:ok, _pid} = start_in(root, "ls; echo oops >&2; sleep 30")

      assert_receive {:pea_task, "t1", {:log, "here.txt\noops\n"}}, @wait
    end
  end

  describe "exit" do
    test "is a notification with the status and the output, then the task stops" do
      {:ok, pid} = ConformanceTest.start(Pea.BackgroundTask.Bash, "echo done; exit 3")
      monitor = Process.monitor(pid)

      assert_receive {:pea_task, "t1", {:log, "done\n"}}, @wait

      assert_receive {:pea_task, "t1",
                      {:notify, [%Content.Text{text: note}, %Content.Text{text: tail}]}},
                     @wait

      assert note == "bash task exited with status 3: echo done; exit 3"
      assert tail == "done\n"

      # :noproc when the command finished before the monitor was set.
      assert_receive {:DOWN, ^monitor, :process, ^pid, reason} when reason in [:normal, :noproc],
                     @wait
    end

    test "a command that printed nothing says so" do
      {:ok, _pid} = ConformanceTest.start(Pea.BackgroundTask.Bash, "true")

      assert_receive {:pea_task, "t1",
                      {:notify, [%Content.Text{text: note}, %Content.Text{text: tail}]}},
                     @wait

      assert note == "bash task exited with status 0: true"
      assert tail == "(no output)"
    end

    test "output over the cap is cut, and the whole of it is in the file", %{tmp_dir: tmp_dir} do
      path = Path.join(Path.expand(tmp_dir), "out.log")
      command = "printf 'y\\n%.0s' $(seq 1 5000)"

      {:ok, _pid} =
        ConformanceTest.start(Pea.BackgroundTask.Bash, {command, max_bytes: 100, path: path})

      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{}, %Content.Text{text: text}]}},
                     @wait

      assert text =~ "showing the last 100 of 10000 bytes"
      assert text =~ "the whole of the output is in #{path}"
      assert File.read!(path) == String.duplicate("y\n", 5_000)
    end

    test "the file stops at its cap", %{tmp_dir: tmp_dir} do
      path = Path.join(Path.expand(tmp_dir), "out.log")
      command = "printf 'y\\n%.0s' $(seq 1 5000)"
      opts = [max_bytes: 100, max_file_bytes: 1_000, path: path]

      {:ok, _pid} = ConformanceTest.start(Pea.BackgroundTask.Bash, {command, opts})

      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{}, %Content.Text{text: text}]}},
                     @wait

      assert text =~ "the first 1000 of 10000 bytes of the output are in #{path}"
      assert File.read!(path) == String.duplicate("y\n", 500)
    end
  end

  describe "stop" do
    test "kills the command and its children", %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      marker = Path.join(root, "grandchild.txt")

      {:ok, pid} = start_in(root, "bash -c 'sleep 1; echo alive > grandchild.txt' &\nwait")
      monitor = Process.monitor(pid)

      assert {:ok, _summary} = BackgroundTask.action(pid, "stop", %{})
      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, @wait

      Process.sleep(1_500)
      refute File.exists?(marker)
    end
  end

  describe "in an env" do
    test "the command runs in the context's env", %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      env = TestEnv.new(root, test: self())

      {:ok, pid} = start_in(root, "echo hi; sleep 30", env: env)

      assert_receive {:pea_task, "t1", {:log, "hi\n"}}, @wait
      assert_received {:env_run, "bash /tmp/pea/cmd-" <> _, ^root}

      monitor = Process.monitor(pid)
      assert {:ok, _summary} = BackgroundTask.action(pid, "stop", %{})
      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, @wait
      assert_receive {:env_kill, handle} when is_pid(handle)
    end

    test "a command the env refuses fails the start", %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      env = TestEnv.new(root, refuse: "no holder")

      assert {:error, {:env, "no holder"}} = start_in(root, "sleep 30", env: env)
    end
  end

  defp start_in(root, command, fields \\ []) do
    ConformanceTest.start(Pea.BackgroundTask.Bash, command, context: [root: root] ++ fields)
  end
end
