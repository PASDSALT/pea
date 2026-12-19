defmodule Pea.BackgroundTask.AgentTest do
  @moduledoc """
  A child session run by a task, with the test process standing in for the parent.

  The child's model is a loopback server replaying the captured haiku, so every turn it
  takes ends the same way and what is checked is what the task makes of it.
  """

  use ExUnit.Case, async: true

  import Pea.Test.Sessions, only: [haiku_model: 0, haiku_model: 1, haiku: 0]

  alias Pea.API.LoopbackServer
  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.Agent
  alias Pea.BackgroundTask.ConformanceTest
  alias Pea.Content
  alias Pea.Core.State
  alias Pea.Test.Env, as: TestEnv
  alias Pea.Test.Sessions

  doctest Pea.BackgroundTask.Agent

  use Pea.BackgroundTask.ConformanceTest,
    task: Agent,
    arg: {"write a haiku", [model: haiku_model()]}

  @turn 2_000

  describe "the child" do
    test "is started with the prompt, and its events reach the parent as they are" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:entries, [asked]}}}},
                     @turn

      assert Pea.Message.text(asked.message) == "write a haiku"

      assert_receive {:pea_task, "t1", {:event, {:pea_session, ^child, {:turn_end, :stop}}}},
                     @turn

      assert {:ok, %{kind: "agent", summary: "write a haiku (idle)"}} =
               BackgroundTask.describe(pid)

      assert Pea.whereis(child) != nil
    end

    test "its text reaches the parent as one chunk before the report, and the ring keeps it" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{text: report}]}}, @turn
      assert [head, words] = String.split(report, ":\n", parts: 2)
      assert head =~ ~r/^agent \S+ finished \(stop\)$/
      assert words == haiku()

      # Already in the mailbox when the report is: the flush was sent first. Fifty-two
      # deltas, one message.
      assert_received {:pea_task, "t1", {:log, text}}
      assert text == haiku()
      refute_received {:pea_task, "t1", {:log, _more}}

      assert {:ok, logged} = BackgroundTask.action(pid, "logs", %{})
      assert logged == haiku()
    end

    test "a slow child's text is sent every 100 ms" do
      body = File.read!("test/fixtures/llama_cpp_messages_haiku.sse")
      {first, second} = split_at_delta(body, 20)

      script = [
        {:status, 200, [{"content-type", "text/event-stream"}]},
        {:chunks, first, :whole},
        # Six 100 ms flushes, for the first to land under a loaded suite, and under the
        # test config's 1 s receive timeout.
        {:sleep, 600},
        {:chunks, second, :whole},
        :close
      ]

      {:ok, _pid} =
        ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model(script: script)]})

      assert_receive {:pea_task, "t1", {:log, head}}, @turn
      refute_received {:pea_task, "t1", {:event, {:pea_session, _child, {:turn_end, _}}}}
      assert head != "" and String.starts_with?(haiku(), head)

      assert_receive {:pea_task, "t1", {:notify, _report}}, @turn
      assert_received {:pea_task, "t1", {:log, tail}}
      assert head <> tail == haiku()
    end

    test "a failed turn is reported as the error" do
      refused =
        LoopbackServer.error(
          401,
          ~s({"error":{"type":"authentication_error","message":"Invalid API Key"}})
        )

      model = haiku_model(script: refused)

      {:ok, _pid} =
        ConformanceTest.start(Agent, {"write a haiku", [model: model, retry: [max_retries: 0]]})

      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{text: report}]}}, @turn
      assert report =~ ~r/^agent \S+ failed: /
    end

    test "inherits the parent's model, root, storage and retry, and takes the rest from the preset" do
      store = Sessions.store()

      parent = [
        model: haiku_model(),
        root: "/tmp",
        storage: store,
        retry: [max_retries: 1],
        tool_timeout: 45_000,
        system: "the parent's prompt",
        tools: [Pea.Tool.Read]
      ]

      {:ok, _pid} =
        ConformanceTest.start(Agent, {"write a haiku", [system: "the child's prompt"]},
          context: [session_opts: parent]
        )

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}}, @turn
      assert {:idle, data} = :sys.get_state(Pea.whereis(child))

      assert State.context(data.core).system == "the child's prompt"
      assert data.tools == []
      assert data.tool_context.root == "/tmp"
      assert data.storage == store
      assert data.retry_policy.max_retries == 1
      assert data.tool_timeout == 45_000
      assert data.core |> State.model() |> Map.fetch!(:id) == "pea-probe-2"
    end

    test "shares the parent's env, over the preset's" do
      env = TestEnv.new(File.cwd!(), test: self())
      parent = [model: haiku_model(), storage: Sessions.store()]
      preset = [env: {TestEnv, test: self()}]

      {:ok, _pid} =
        ConformanceTest.start(Agent, {"write a haiku", preset},
          context: [session_opts: parent, env: env]
        )

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}}, @turn
      assert {:idle, data} = :sys.get_state(Pea.whereis(child))

      assert data.tool_context.env == env
      refute_received {:env_start, _opts}
    end

    test "a parent with no env gives the child a local one" do
      parent = [model: haiku_model(), storage: Sessions.store()]

      {:ok, _pid} =
        ConformanceTest.start(Agent, {"write a haiku", []}, context: [session_opts: parent])

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}}, @turn
      assert {:idle, data} = :sys.get_state(Pea.whereis(child))

      assert {Pea.Env.Local, _state} = data.tool_context.env
    end

    test "drops the agent tool from the preset's tools, in either form, and says so" do
      # Two agent entries would be refused by the session as one name claimed twice, so
      # the child starting at all shows both forms were dropped before it saw them.
      preset = [tools: [Pea.Tool.Agent, {Pea.Tool.Agent, types: %{}}, Pea.Tool.Read]]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _pid} =
            ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()] ++ preset})
        end)

      assert log =~ "task t1: dropped Pea.Tool.Agent from the child's tools"

      # The tools are settled before the child's first turn: any event names it.
      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, _event}}}, @turn
      assert {_state, %{tools: [Pea.Tool.Read]}} = :sys.get_state(Pea.whereis(child))
    end

    test "drops the agent tool before the codemode tool is built" do
      preset = [
        tools: [{Pea.Tool.Agent, codemode: :only}, {Pea.Tool.Read, codemode: :on}],
        codemode: [runtime: SomeRuntime]
      ]

      capture = fn ->
        {:ok, _pid} =
          ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()] ++ preset})
      end

      assert ExUnit.CaptureLog.capture_log(capture) =~ "dropped Pea.Tool.Agent"

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, _event}}}, @turn
      assert {_state, %{tools: tools}} = :sys.get_state(Pea.whereis(child))

      assert tools == [
               Pea.Tool.Read,
               {Pea.Tool.Codemode, runtime: SomeRuntime, shared: [Pea.Tool.Read], exclusive: []}
             ]
    end
  end

  describe "send" do
    test "continues an idle child, and each turn is reported" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert_receive {:pea_task, "t1", {:notify, _first}}, @turn

      assert {:ok, "sent to agent " <> _id} =
               BackgroundTask.action(pid, "send", %{"message" => "again"})

      assert_receive {:pea_task, "t1", {:notify, [%Content.Text{text: report}]}}, @turn
      assert report =~ "finished (stop)"
    end

    test "the summary says whether the child is working or idle" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert {:ok, %{summary: "write a haiku (working)"}} = BackgroundTask.describe(pid)

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}},
                     @turn

      assert {:ok, %{summary: "write a haiku (idle)"}} = BackgroundTask.describe(pid)
      assert_receive {:pea_task, "t1", {:notify, _first}}, @turn

      # The child's own background task printing doesn't make the child busy.
      send(pid, {:pea_session, child, {:task_output, "t9", "listening\n"}})
      assert {:ok, %{summary: "write a haiku (idle)"}} = BackgroundTask.describe(pid)

      assert {:ok, _sent} = BackgroundTask.action(pid, "send", %{"message" => "again"})
      assert {:ok, %{summary: "write a haiku (working)"}} = BackgroundTask.describe(pid)

      assert_receive {:pea_task, "t1", {:notify, _second}}, @turn
      assert {:ok, %{summary: "write a haiku (idle)"}} = BackgroundTask.describe(pid)
    end

    test "needs a message" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert BackgroundTask.action(pid, "send", %{}) ==
               {:error, ~s("message" must be a non-empty string)}
    end
  end

  describe "the end" do
    test "stop stops the child session" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}}, @turn
      child_pid = Pea.whereis(child)
      monitor = Process.monitor(child_pid)

      assert {:ok, _summary} = BackgroundTask.action(pid, "stop", %{})
      assert_receive {:DOWN, ^monitor, :process, ^child_pid, :shutdown}, @turn
    end

    # An abnormal exit on purpose: a session that vanished from under its task is what a
    # parent should hear about, and the wrapper reports any exit but a quiet one. The
    # report the process logs on its way out is the price, captured here.
    test "the child's session going away ends the task with a reason" do
      {:ok, pid} = ConformanceTest.start(Agent, {"write a haiku", [model: haiku_model()]})
      monitor = Process.monitor(pid)

      assert_receive {:pea_task, "t1", {:event, {:pea_session, child, {:turn_end, :stop}}}}, @turn

      # A flush with nothing held sends nothing.
      assert_receive {:pea_task, "t1", {:log, _turn}}, @turn
      send(pid, :flush)
      refute_receive {:pea_task, "t1", {:log, _nothing}}, 150

      # What the task holds when the child goes leaves before the task does.
      send(pid, {:pea_session, child, {:text_delta, 0, "held"}})

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = Pea.stop_session(child)

        assert_receive {:pea_task, "t1", {:log, "held"}}, @turn
        assert_receive {:DOWN, ^monitor, :process, ^pid, {:agent_session_down, :shutdown}}, @turn
      end)
    end
  end

  # The SSE body in two halves, cut on a frame boundary after the nth text delta.
  defp split_at_delta(body, n) do
    frame = "\nevent: content_block_delta"
    [head | frames] = String.split(body, frame)
    {kept, rest} = Enum.split(frames, n)

    {Enum.join([head | kept], frame), frame <> Enum.join(rest, frame)}
  end
end
