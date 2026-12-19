defmodule Pea.Tool.AgentTest do
  use ExUnit.Case, async: true

  import Pea.Test.Sessions, only: [haiku_model: 0, idle_session: 1]

  alias Pea.Session.Entry
  alias Pea.Tool.Agent
  alias Pea.Tool.Context

  @turn 2_000

  @types %{
    "default" => [description: "A general assistant."],
    "explore" => [description: "Reads code.", system: "Read. Never write."],
    "quiet" => []
  }

  describe "spec/1" do
    test "names itself, requires a prompt, and lists the types with default first" do
      spec = Agent.spec(types: @types)

      assert spec.name == "agent"
      assert spec.input_schema["required"] == ["prompt"]
      assert spec.input_schema["properties"]["type"]["enum"] == ["default", "explore", "quiet"]

      assert spec.input_schema["properties"]["type"]["description"] ==
               "The kind of agent. default: A general assistant. explore: Reads code. quiet."

      assert spec.description =~ "notification"
    end

    test "with no types there is one, default" do
      assert Agent.spec([]).input_schema["properties"]["type"]["enum"] == ["default"]
    end
  end

  describe "execute/2" do
    setup do
      model = haiku_model()
      {session, pid} = idle_session(model: model)

      context =
        Context.new(
          root: File.cwd!(),
          session: pid,
          session_id: session,
          session_opts: [model: model],
          tool_call_id: "c1",
          opts: [types: @types]
        )

      {:ok, session: session, context: context}
    end

    test "starts an agent of the type, and its report wakes the parent", ctx do
      assert {:ok, "Started background task " <> <<id::binary-size(6), rest::binary>>} =
               Agent.execute(%{"prompt" => "write a haiku", "type" => "explore"}, ctx.context)

      assert rest ==
               " (agent: explore).\nActions: send, stop, logs. " <>
                 "Use manage_task. The agent's report arrives as a notification."

      assert [%{id: ^id, kind: "agent", summary: "write a haiku (working)"}] =
               Pea.tasks(ctx.session)

      session = ctx.session
      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "task:#{id}"
      assert Pea.Message.text(Pea.Message.user(entry.content)) =~ "finished (stop)"
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "the type defaults to default", ctx do
      assert {:ok, "Started background task " <> <<_id::binary-size(6), rest::binary>>} =
               Agent.execute(%{"prompt" => "write a haiku"}, ctx.context)

      assert String.starts_with?(rest, " (agent: default).")
    end

    test "a type not configured is refused, naming the types", ctx do
      assert refused(ctx, %{"prompt" => "hi", "type" => "nope"}) ==
               ~s(agent: invalid arguments:\n"type": value must be one of the enum values: "default", "explore" or "quiet")

      assert refused(ctx, %{"prompt" => "hi", "type" => 3}) ==
               ~s(agent: invalid arguments:\n"type": value is not of type string\n"type": value must be one of the enum values: "default", "explore" or "quiet")
    end

    test "a prompt is required", ctx do
      assert refused(ctx, %{"prompt" => ""}) ==
               ~s(agent: invalid arguments:\n"prompt": value length must be at least 1 but is 0)

      assert refused(ctx, %{}) == "agent: invalid arguments:\nproperty 'prompt' is required"
    end

    test "outside a session there is nothing to run under" do
      context = Context.new(root: File.cwd!(), tool_call_id: "c1")

      assert Agent.execute(%{"prompt" => "hi"}, context) ==
               {:error, "agent: an agent needs a session to run under, and this call has none"}
    end
  end

  defp refused(ctx, arguments) do
    result = Pea.Tool.run(Agent, arguments, %{ctx.context | tool_call_id: "c1"})
    assert result.error?
    Pea.Message.text(result)
  end
end
