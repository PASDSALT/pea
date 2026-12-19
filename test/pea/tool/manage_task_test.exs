defmodule Pea.Tool.ManageTaskTest do
  use ExUnit.Case, async: true

  alias Pea.BackgroundTask
  alias Pea.Test.BackgroundTasks
  alias Pea.Test.BackgroundTasks.Echo
  alias Pea.Test.Sessions
  alias Pea.Tool
  alias Pea.Tool.Bash
  alias Pea.Tool.Context
  alias Pea.Tool.ManageTask

  setup do
    {session, pid} = Sessions.idle_session()
    {:ok, id, _actions} = BackgroundTasks.start(pid, Echo, [], "c0")

    context =
      Context.new(root: File.cwd!(), session: pid, session_id: session, tool_call_id: "c1")

    {:ok, session: session, context: context, id: id}
  end

  describe "spec/1" do
    test "names itself, and requires the task and the action" do
      spec = ManageTask.spec([])

      assert spec.name == "manage_task"
      assert spec.input_schema["required"] == ["task", "action"]
      assert spec.input_schema["properties"]["args"]["type"] == "object"
      assert spec.description =~ "do not poll"
      assert spec.description =~ "list_tasks"
    end
  end

  describe "execute/2" do
    test "returns the task's reply, either way", %{context: context, id: id} do
      assert ManageTask.execute(
               %{"task" => id, "action" => "send", "args" => %{"text" => "hi"}},
               context
             ) ==
               {:ok, "echo: hi"}

      assert ManageTask.execute(%{"task" => id, "action" => "send"}, context) ==
               {:error, ~s("text" must be a string)}

      assert ManageTask.execute(%{"task" => id, "action" => "logs"}, context) == {:ok, "hi\n"}
    end

    test "stops a task", %{context: context, session: session, id: id} do
      assert {:ok, stopped} = ManageTask.execute(%{"task" => id, "action" => "stop"}, context)
      assert stopped == "stopped #{id} (echo: echoed 0 messages)"

      assert Pea.tasks(session) == []
    end

    test "an unknown action is the task's own error", %{context: context, id: id} do
      assert ManageTask.execute(%{"task" => id, "action" => "dance"}, context) ==
               {:error, ~s(unknown action "dance". Actions: send, finish, stop, logs)}
    end

    test "an id no task has names the tasks that are running", %{context: context, id: id} do
      assert ManageTask.execute(%{"task" => "t9", "action" => "logs"}, context) ==
               {:error, "manage_task: no such task: t9. Running: #{id} (echo)"}

      {:ok, _summary} = Pea.task_action(context.session, id, "stop")

      assert ManageTask.execute(%{"task" => "t9", "action" => "logs"}, context) ==
               {:error, "manage_task: no such task: t9. No background tasks"}
    end

    test "bad arguments are worded as sentences", %{context: context, id: id} do
      assert refused(%{"action" => "logs"}, context) ==
               "manage_task: invalid arguments:\nproperty 'task' is required"

      assert refused(%{"task" => id, "action" => ""}, context) ==
               ~s(manage_task: invalid arguments:\n"action": value length must be at least 1 but is 0)

      assert refused(%{"task" => id, "action" => "logs", "args" => 5}, context) ==
               ~s(manage_task: invalid arguments:\n"args": value is not of type object)

      assert refused(%{"task" => id, "action" => "logs", "tail_bytes" => 500}, context) ==
               "manage_task: invalid arguments:\nadditional properties are not allowed but found property 'tail_bytes'"
    end

    test "outside a session there is nothing to act on" do
      context = Context.new(root: File.cwd!(), tool_call_id: "c1")

      assert ManageTask.execute(%{"task" => "t1", "action" => "logs"}, context) ==
               {:error, "manage_task: there is no session to look for the task in"}
    end

    test "the :timeout option bounds the wait", %{context: context, id: id} do
      task = Pea.Runtime.Registry.whereis({context.session_id, id})

      :sys.suspend(task)

      assert {:error, message} =
               ManageTask.execute(%{"task" => id, "action" => "logs"}, %{
                 context
                 | opts: [timeout: 50]
               })

      assert message =~ ~s(did not answer "logs" within 50ms)
      :sys.resume(task)
    end

    test "wait is rejected on tasks that do not advertise it", %{context: context, id: id} do
      assert ManageTask.execute(%{"task" => id, "action" => "wait"}, context) ==
               {:error, ~s(unknown action "wait". Actions: send, finish, stop, logs)}
    end

    test "wait returns immediately when a waitable task exits", %{context: context} do
      assert {:ok, "Started background task " <> <<bash_id::binary-size(6), _::binary>>} =
               Bash.execute(%{"command" => "sleep 30", "background" => true}, context)

      task_pid = BackgroundTask.whereis(context.session_id, bash_id)

      waiter =
        Task.async(fn ->
          ManageTask.execute(
            %{"task" => bash_id, "action" => "wait", "args" => %{"timeout_ms" => 5_000}},
            context
          )
        end)

      await_monitored(task_pid, waiter.pid)

      assert {:ok, _} = ManageTask.execute(%{"task" => bash_id, "action" => "stop"}, context)
      assert Task.await(waiter, 2_000) == {:ok, "task finished (stopped)"}
    end

    test "wait reports still running on timeout_ms, accepts nil timeout_ms, and clamps to deadline",
         %{context: context, session: session} do
      assert {:ok, "Started background task " <> <<bash_id::binary-size(6), _::binary>>} =
               Bash.execute(%{"command" => "sleep 30", "background" => true}, context)

      assert ManageTask.execute(
               %{"task" => bash_id, "action" => "wait", "args" => %{"timeout_ms" => 30}},
               context
             ) == {:ok, "still running after 30ms"}

      deadline = System.monotonic_time(:millisecond) + 2_050

      assert {:ok, "still running after " <> rest} =
               ManageTask.execute(
                 %{"task" => bash_id, "action" => "wait", "args" => %{"timeout_ms" => nil}},
                 %{context | deadline: deadline}
               )

      {ms, "ms"} = Integer.parse(rest)
      assert ms in 1..55

      assert Enum.any?(Pea.tasks(session), &(&1.id == bash_id))
      assert {:ok, _} = Pea.task_action(session, bash_id, "stop")
    end

    test "wait rejects a non-positive or non-integer timeout_ms", %{context: context} do
      assert {:ok, "Started background task " <> <<bash_id::binary-size(6), _::binary>>} =
               Bash.execute(%{"command" => "sleep 30", "background" => true}, context)

      for bad <- [0, -10, "100"] do
        assert ManageTask.execute(
                 %{"task" => bash_id, "action" => "wait", "args" => %{"timeout_ms" => bad}},
                 context
               ) == {:error, ~s("timeout_ms" must be a positive integer)}
      end

      assert {:ok, _} = Pea.task_action(context.session, bash_id, "stop")
    end

    test "runs through Pea.Tool.run/3 as a result", %{context: context, id: id} do
      result = Tool.run(ManageTask, %{"task" => id, "action" => "logs"}, context)

      refute result.error?
      assert Pea.Message.text(result) == "(no output)"
    end
  end

  defp refused(arguments, context) do
    result = Pea.Tool.run(ManageTask, arguments, %{context | tool_call_id: "c1"})
    assert result.error?
    Pea.Message.text(result)
  end

  defp await_monitored(target, monitor_pid, attempts \\ 100) do
    {:monitored_by, pids} = Process.info(target, :monitored_by)

    cond do
      monitor_pid in pids ->
        :ok

      attempts > 0 ->
        Process.sleep(10)
        await_monitored(target, monitor_pid, attempts - 1)

      true ->
        flunk("expected #{inspect(monitor_pid)} to monitor #{inspect(target)}")
    end
  end
end
