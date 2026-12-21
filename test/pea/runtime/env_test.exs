defmodule Pea.Runtime.EnvTest do
  use ExUnit.Case, async: true

  alias Pea.Env.Local
  alias Pea.Test.Env, as: TestEnv
  alias Pea.Test.Sessions
  alias Pea.Tool.Bash

  @moduletag :tmp_dir

  # Longer than a command takes and its output is flushed.
  @wait 2_000

  setup %{tmp_dir: tmp_dir} do
    {:ok, root: Path.expand(tmp_dir)}
  end

  test "the session starts the env over its root and puts it on the tool context",
       %{root: root} do
    {session, pid} = Sessions.idle_session(root: root, env: {TestEnv, test: self(), image: "dev"})

    assert_received {:env_start, opts}
    assert opts[:root] == root
    assert opts[:session_id] == session
    assert opts[:image] == "dev"

    assert {TestEnv, %{}} = tool_context(pid).env
  end

  test "setup runs once when the session starts", %{root: root} do
    Sessions.idle_session(root: root, env: {TestEnv, test: self(), setup: "echo ready"})

    assert_received {:env_run, "echo ready", ^root}
  end

  test "a bash call runs in the session's env", %{root: root} do
    {_session, pid} = Sessions.idle_session(root: root, env: {TestEnv, test: self()})
    context = %{tool_context(pid) | tool_call_id: "c1"}

    assert Bash.execute(%{"command" => "pwd"}, context) == {:ok, root <> "\n"}
    assert_received {:env_run, "bash /tmp/pea/cmd-" <> _, ^root}
  end

  test "a background bash call runs in the session's env", %{root: root} do
    {session, pid} = Sessions.idle_session(root: root, env: {TestEnv, test: self()})
    context = %{tool_context(pid) | tool_call_id: "c1"}

    assert {:ok, "Started background task " <> <<id::binary-size(6), _rest::binary>>} =
             Bash.execute(%{"command" => "echo hi; sleep 30", "background" => true}, context)

    assert_receive {:pea_session, ^session, {:task_output, ^id, "hi\n"}}, @wait
    assert_received {:env_run, "bash /tmp/pea/cmd-" <> _, ^root}
  end

  test "stopping the session stops the env", %{root: root} do
    {session, _pid} = Sessions.idle_session(root: root, env: {TestEnv, test: self()})

    refute_received :env_stop
    assert :ok = Pea.stop_session(session)
    assert_received :env_stop
  end

  test "a driver that can't start fails the session start", %{root: root} do
    model = Pea.Model.new(Pea.API.LocalMessages, "nobody", base_url: "http://127.0.0.1:9")

    assert Pea.start_session(
             model: model,
             root: root,
             env: {TestEnv, fail_start: "bwrap is not on the PATH"}
           ) == {:error, {:shutdown, {:env, "bwrap is not on the PATH"}}}
  end

  test "a shared env is used and never stopped", %{root: root} do
    env = TestEnv.new(root, test: self())
    {session, pid} = Sessions.idle_session(root: root, env: {:shared, env})

    assert tool_context(pid).env == env
    assert :ok = Pea.stop_session(session)
    refute_received :env_stop
  end

  test "a session with no env gets a local one on its root", %{root: root} do
    {_session, pid} = Sessions.idle_session(root: root)

    assert tool_context(pid).env == Local.env(root)
  end

  defp tool_context(pid) do
    {_state, data} = :sys.get_state(pid)
    data.tool_context
  end
end
