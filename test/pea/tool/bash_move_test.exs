defmodule Pea.Tool.BashMoveTest do
  # A foreground command still running at its timeout becomes a background task.
  use ExUnit.Case, async: true

  alias Pea.Session.Entry
  alias Pea.Test.Env, as: TestEnv
  alias Pea.Test.Sessions
  alias Pea.Tool.Bash

  @moduletag :tmp_dir

  @wait 5_000

  setup %{tmp_dir: tmp_dir} = tags do
    root = Path.expand(tmp_dir)
    {session, pid} = Sessions.idle_session([root: root] ++ (tags[:session] || []))
    {_state, data} = :sys.get_state(pid)
    context = %{data.tool_context | tool_call_id: "c1"}
    {:ok, root: root, session: session, context: context}
  end

  defp bash(context, command, timeout_ms),
    do: Bash.execute(%{"command" => command, "timeout_ms" => timeout_ms}, context)

  test "a command still running at the timeout keeps running as a background task",
       %{session: session, context: context} do
    assert {:ok, text} = bash(context, "echo before; sleep 1; echo after; sleep 30", 300)

    assert [_, id] =
             Regex.run(
               ~r/^bash: still running after 300ms\. It is now background task (t\w{5}) and keeps running\./,
               text
             )

    assert text =~ "Use manage_task.\nbefore\n"
    assert [%{id: ^id, kind: "bash"}] = Pea.tasks(session)

    assert_receive {:pea_session, ^session, {:task_output, ^id, "after\n"}}, @wait
  end

  test "no output is lost or reordered across the handover", %{session: session, context: context} do
    command = "for i in $(seq 1 60); do echo $i; sleep 0.01; done"

    assert {:ok, text} = bash(context, command, 150)
    [_, id] = Regex.run(~r/background task (t\w{5})/, text)

    assert_receive {:pea_session, ^session,
                    {:entries, [%Entry.Notification{source: "task:" <> ^id} = entry]}},
                   @wait

    output = Enum.map_join(entry.content, fn %Pea.Content.Text{text: text} -> text end)
    assert output =~ "exited with status 0"
    assert output =~ Enum.map_join(1..60, &"#{&1}\n")
  end

  @tag session: [env: {TestEnv, []}]
  test "an env without handoff kills the command, as before", %{context: context} do
    assert {:error, "bash: killed after 200ms" <> _} = bash(context, "sleep 30", 200)
  end

  test "a call from a script is killed, as before", %{context: context} do
    assert {:error, "bash: killed after 200ms" <> _} =
             bash(%{context | caller: :codemode}, "sleep 30", 200)
  end
end
