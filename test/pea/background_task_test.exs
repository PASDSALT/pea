defmodule Pea.BackgroundTaskTest do
  @moduledoc """
  The process around a manager, with the test process standing in for the session.

  Every effect a manager performs is a message to its session, so what a task does is
  what arrives here. `Pea.Runtime.ServerTest` covers the session's side.
  """

  use ExUnit.Case, async: true

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.ConformanceTest
  alias Pea.Content
  alias Pea.Test.BackgroundTasks
  alias Pea.Test.BackgroundTasks.Echo
  alias Pea.Test.Sessions
  alias Pea.Tool.Context

  doctest Pea.BackgroundTask

  use Pea.BackgroundTask.ConformanceTest, task: Echo, arg: []

  describe "start/4" do
    test "outside a session it is refused" do
      context = Context.new(root: "/app", tool_call_id: "call_1")

      assert BackgroundTask.start(context, Echo, []) == {:error, :no_session}
    end

    test "an id is \"t\" and five random characters" do
      for _n <- 1..100 do
        assert BackgroundTask.new_id() =~ ~r/\At[0-9a-hjkmnp-tv-z]{5}\z/
      end
    end

    # The same seed draws the same ids, so the first draw is taken before the start.
    test "a taken id is drawn again" do
      {session, pid} = Sessions.idle_session()
      seed = :rand.seed(:exsss, {1, 2, 3})
      taken = BackgroundTask.new_id()
      test = self()

      holder =
        spawn_link(fn ->
          {:ok, _owner} = Registry.register(Pea.Runtime.Registry, {session, taken}, 0)
          send(test, :held)
          Process.sleep(:infinity)
        end)

      assert_receive :held
      :rand.seed(seed)

      assert {:ok, id, _actions} = BackgroundTasks.start(pid, Echo, [], nil)
      refute id == taken
      assert BackgroundTask.whereis(session, taken) == holder
    end

    test "the task announces itself to the session before anything else" do
      {:ok, pid} = ConformanceTest.start(Echo, say: "early\n")

      assert_receive {:pea_task, "t1", first}
      assert_receive {:pea_task, "t1", second}
      assert first == {:started, pid, %{kind: "echo", summary: "echoed 0 messages"}}
      assert second == {:log, "early\n"}
    end

    test "the task's last message to the session is its stop reason" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      {:ok, _summary} = BackgroundTask.action(pid, "stop", %{})

      assert_receive {:pea_task, "t1", {:stopped, :shutdown}}
    end
  end

  describe "list/1 and whereis/2" do
    test "find a session's running tasks, in start order" do
      {session, pid} = Sessions.idle_session()
      {:ok, first, _actions} = BackgroundTasks.start(pid, Echo, [], nil)
      {:ok, second, _actions} = BackgroundTasks.start(pid, Echo, [], nil)

      assert [%{id: ^first, kind: "echo"}, %{id: ^second, kind: "echo"}] =
               BackgroundTask.list(session)

      task = BackgroundTask.whereis(session, second)
      assert BackgroundTask.action(task, "send", %{"text" => "hi"}) == {:ok, "echo: hi"}
      assert BackgroundTask.whereis(session, "tnone0") == nil
    end

    test "find nothing for a session that is not running" do
      assert BackgroundTask.list("no-such-session") == []
      assert BackgroundTask.whereis("no-such-session", "t1") == nil
    end
  end

  describe "init/2" do
    test "is handed the context, and a refusal fails the start" do
      {:ok, _pid} = ConformanceTest.start(Echo, reporter: self())

      assert_receive {:task_init, %BackgroundTask.Context{} = context}
      assert context.session == self()
      assert context.task_id == "t1"
      assert context.tool_call_id == "call_1"
      assert context.root == File.cwd!()

      assert ConformanceTest.start(Echo, fail: :no_thanks) == {:error, :no_thanks}
    end
  end

  describe "effects" do
    test "output reaches the session and the ring, and logs reads the ring back" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      assert {:ok, "echo: one"} = BackgroundTask.action(pid, "send", %{"text" => "one"})
      assert_receive {:pea_task, "t1", {:log, "one\n"}}

      send(pid, {:say, "two\n"})
      assert_receive {:pea_task, "t1", {:log, "two\n"}}

      assert {:ok, "one\ntwo\n"} = BackgroundTask.action(pid, "logs", %{})
      assert {:ok, "wo\n"} = BackgroundTask.action(pid, "logs", %{"tail_bytes" => 3})
      assert {:ok, %{summary: "echoed 1 messages"}} = BackgroundTask.describe(pid)
    end

    test "a notification and an event reach the session as they are" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      send(pid, {:event, {:pea_session, "child", {:turn_end, :stop}}})

      assert_receive {:pea_task, "t1", {:event, {:pea_session, "child", {:turn_end, :stop}}}}

      assert {:ok, "finishing"} = BackgroundTask.action(pid, "finish", %{})
      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{text: "echo finished after 0"}]}}
    end

    test "a notification with :logs carries the last output as its own block" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      send(pid, {:notify_logs, "quiet"})

      assert_receive {:pea_task, "t1",
                      {:notify,
                       [
                         %Content.Text{text: "quiet"},
                         %Content.Text{text: "Last output:\n(no output)"}
                       ]}}

      send(pid, {:say, "one\n"})
      send(pid, {:notify_logs, [Content.text("loud"), Content.text("er")]})

      assert_receive {:pea_task, "t1",
                      {:notify,
                       [
                         %Content.Text{text: "loud"},
                         %Content.Text{text: "er"},
                         %Content.Text{text: "Last output:\none\n"}
                       ]}}
    end

    test "logs on a task that printed nothing says so" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      assert {:ok, "(no output)"} = BackgroundTask.action(pid, "logs", %{})
    end
  end

  describe "the ring" do
    test "keeps the newest bytes up to :ring_bytes, whole chunks at a time" do
      {:ok, pid} = ConformanceTest.start(Echo, [], ring_bytes: 10)

      for text <- ["aaaa", "bbbb", "cccc"], do: send(pid, {:say, text})
      send(pid, {:say, ""})

      # Twelve bytes in, ten allowed: the oldest chunk goes whole.
      assert {:ok, "bbbbcccc"} = BackgroundTask.action(pid, "logs", %{})
    end

    test "a single chunk over the cap is cut to its last bytes, on a character boundary" do
      {:ok, pid} = ConformanceTest.start(Echo, [], ring_bytes: 5)

      send(pid, {:say, "ab€cd"})

      # "€" is three bytes; the last five bytes of the chunk start inside it.
      assert {:ok, "cd"} = BackgroundTask.action(pid, "logs", %{"tail_bytes" => 4})
      assert {:ok, "€cd"} = BackgroundTask.action(pid, "logs", %{})
    end

    test ":tail_bytes is the default for logs" do
      {:ok, pid} = ConformanceTest.start(Echo, [], tail_bytes: 2)

      send(pid, {:say, "hello"})

      assert {:ok, "lo"} = BackgroundTask.action(pid, "logs", %{})
      assert {:ok, "hello"} = BackgroundTask.action(pid, "logs", %{"tail_bytes" => 100})
    end
  end

  describe "exits" do
    test "a manager's own stop exits :normal, and terminate/2 sees the reason" do
      {:ok, pid} = ConformanceTest.start(Echo, reporter: self())
      monitor = Process.monitor(pid)

      assert {:ok, "finishing"} = BackgroundTask.action(pid, "finish", %{})
      assert_receive {:task_terminated, :normal}
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    end

    test "a crash in handle_info/2 is the exit reason" do
      {:ok, pid} = ConformanceTest.start(Echo, reporter: self())
      monitor = Process.monitor(pid)

      # The report is logged on the way out, so the exit waits on the logger.
      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, :crash)
        assert_receive {:DOWN, ^monitor, :process, ^pid, {%RuntimeError{}, _stack}}, 2_000
      end)

      assert_receive {:task_terminated, {%RuntimeError{message: "echo crashed on purpose"}, _}}
    end

    test "an action on a task that has exited is not found" do
      {:ok, pid} = ConformanceTest.start(Echo, [])

      assert {:ok, _summary} = BackgroundTask.action(pid, "stop", %{})
      assert BackgroundTask.action(pid, "send", %{"text" => "hi"}) == {:error, :not_found}
      assert BackgroundTask.describe(pid) == {:error, :not_found}
    end

    test "a task that does not answer in time is an error the model can read" do
      {:ok, pid} = ConformanceTest.start(Echo, [])
      :sys.suspend(pid)

      assert {:error, message} = BackgroundTask.action(pid, "logs", %{}, 50)
      assert message =~ ~s(did not answer "logs" within 50ms)

      :sys.resume(pid)
    end
  end
end
