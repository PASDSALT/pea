defmodule Pea.Tool.ListTasksTest do
  use ExUnit.Case, async: true

  alias Pea.Test.BackgroundTasks
  alias Pea.Test.BackgroundTasks.Echo
  alias Pea.Test.Sessions
  alias Pea.Tool.Context
  alias Pea.Tool.ListTasks

  setup do
    {session, pid} = Sessions.idle_session()

    context =
      Context.new(root: File.cwd!(), session: pid, session_id: session, tool_call_id: "c1")

    {:ok, session: session, pid: pid, context: context}
  end

  describe "spec/1" do
    test "names itself and takes nothing" do
      spec = ListTasks.spec([])

      assert spec.name == "list_tasks"
      assert spec.input_schema == %{"type" => "object", "properties" => %{}}
      assert spec.description =~ "compacted"
    end
  end

  describe "execute/2" do
    test "says so when nothing is running", %{context: context} do
      assert ListTasks.execute(%{}, context) == {:ok, "no background tasks"}
    end

    test "one line per task, in start order", %{context: context, pid: pid} do
      {:ok, first, _actions} = BackgroundTasks.start(pid, Echo, [], "c0")
      {:ok, second, _actions} = BackgroundTasks.start(pid, Echo, [], "c0")
      {:ok, _reply} = Pea.task_action(context.session, second, "send", %{"text" => "hi"})

      assert ListTasks.execute(%{}, context) ==
               {:ok,
                "#{first} (echo): echoed 0 messages. Actions: send, finish, stop, logs\n" <>
                  "#{second} (echo): echoed 1 messages. Actions: send, finish, stop, logs"}
    end

    test "outside a session there is nothing to list" do
      context = Context.new(root: File.cwd!(), tool_call_id: "c1")

      assert ListTasks.execute(%{}, context) ==
               {:error, "list_tasks: there is no session to list the tasks of"}
    end
  end
end
