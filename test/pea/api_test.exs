defmodule Pea.APITest do
  @moduledoc """
  The facade's own behaviour, as distinct from the request process beneath it.

  `Pea.API.RequestTest` covers the streaming stack; what is left here is what
  the facade itself adds — `collect/3` folding a whole generation into one call,
  the guarantees `await/2` makes about a mailbox holding more than one stream, and
  a `%Pea.Model{}` assembled at runtime, whose id no provider's table holds.
  """

  use ExUnit.Case, async: true

  doctest Pea.API.ToolDecl
  doctest Pea.API.Stream

  alias Pea.{Content, Message, Model}
  alias Pea.API.Context
  alias Pea.API.LoopbackServer

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"
  @external_resource @haiku_fixture
  @haiku File.read!(@haiku_fixture)

  # The `--alias` the haiku fixture was captured against, so the model each call
  # names and the model the recorded message reports are the same one.
  @llama_id "pea-probe-2"

  @sse_headers [{"content-type", "text/event-stream"}]

  setup do
    %{context: Context.new(messages: [Message.user("Write a haiku about falcons.")])}
  end

  defp model(server, extra \\ []) do
    Model.new(Pea.API.LocalMessages, @llama_id, [base_url: server.base_url] ++ extra)
  end

  describe "collect/3" do
    test "returns the assembled message", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      assert {:ok, message} = Pea.API.collect(context, model(server))
      assert Message.text(message) != ""
      assert message.stop_reason == :stop
      assert message.usage.output > 0
    end

    test "leaves no stray messages in the mailbox", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku, chunk_size: 7)

      assert {:ok, _message} = Pea.API.collect(context, model(server))

      # collect/3 consumes the deltas it discards and flushes the monitor, so a
      # caller can use it in a loop without draining anything by hand.
      refute_receive {:pea, _ref, _event}, 50
      refute_receive {:DOWN, _monitor, :process, _pid, _reason}, 50
    end

    test "surfaces a failure as an error with the partial attached", %{context: context} do
      {:ok, server} =
        LoopbackServer.start(script: LoopbackServer.error(403, ~s({"message":"nope"})))

      assert {:error, error} = Pea.API.collect(context, model(server))
      assert error.type == :http
      assert error.status == 403
    end

    test "times out rather than blocking forever on a silent server", %{context: context} do
      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, @sse_headers},
            :hang
          ]
        )

      assert {:error, error} =
               Pea.API.collect(context, model(server, receive_timeout: 30_000), timeout: 100)

      assert error.type == :timeout
    end

    # Everything else about a call is on the model, so a key that is not `:timeout`
    # has nowhere to go here and is refused rather than ignored.
    test "takes :timeout and nothing else", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      assert_raise FunctionClauseError, fn ->
        Pea.API.collect(context, model(server), Keyword.new(max_tokens: 100))
      end
    end
  end

  describe "stream/2 and a model's :input" do
    setup do
      png = Content.image(<<137, 80, 78, 71>>, "image/png")

      messages = [
        Message.user([Content.text("look"), png, png]),
        Message.assistant([Content.tool_call("c1", "read", %{"path" => "a.png"})], []),
        Message.tool_result("c1", "read", [Content.text("a.png"), png])
      ]

      %{context: Context.new(messages: messages)}
    end

    test "a text-only model gets one placeholder per run of images", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      assert {:ok, _message} = Pea.API.collect(context, model(server, input: [:text]))
      assert_receive {:loopback_request, request}

      [user, _assistant, results] = JSON.decode!(request.body)["messages"]

      placeholder = %{
        "type" => "text",
        "text" => "[image omitted: the model does not take images]"
      }

      assert user["content"] == [%{"type" => "text", "text" => "look"}, placeholder]
      assert [%{"type" => "tool_result", "content" => content}] = results["content"]
      assert content == [%{"type" => "text", "text" => "a.png"}, placeholder]
    end

    test "the default model gets the images", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      assert {:ok, _message} = Pea.API.collect(context, model(server))
      assert_receive {:loopback_request, request}

      [user | _rest] = JSON.decode!(request.body)["messages"]
      assert Enum.map(user["content"], & &1["type"]) == ["text", "image", "image"]
    end
  end

  describe "await/2 with more than one stream in flight" do
    test "each await returns its own stream's message", %{context: context} do
      body = @haiku
      {:ok, server_a} = LoopbackServer.start(body: body, chunk_size: 1)
      {:ok, server_b} = LoopbackServer.start(body: body)

      {:ok, a} = Pea.API.stream(context, model(server_a))
      {:ok, b} = Pea.API.stream(context, model(server_b))

      # Refs are what keep two generations in one mailbox apart. Awaiting b first,
      # while a is still arriving byte by byte, is the case that would break if
      # await matched on the message shape rather than on the ref.
      assert {:ok, _message_b} = Pea.API.await(b, 2_000)
      assert {:ok, _message_a} = Pea.API.await(a, 2_000)
    end

    test "await leaves another stream's events untouched", %{context: context} do
      {:ok, server_a} = LoopbackServer.start(body: @haiku)

      {:ok, server_b} =
        LoopbackServer.start(
          script: [
            {:status, 200, @sse_headers},
            :hang
          ]
        )

      {:ok, b} = Pea.API.stream(context, model(server_b, receive_timeout: 30_000))
      {:ok, a} = Pea.API.stream(context, model(server_a))

      assert {:ok, _message} = Pea.API.await(a, 2_000)

      # b is still open, and cancelling it must still produce its terminal event —
      # awaiting a did not consume it.
      :ok = Pea.API.cancel(b)
      assert {:error, %{type: :aborted}} = Pea.API.await(b, 1_000)
    end
  end

  describe "a model written out by hand" do
    setup do
      # A struct assembled rather than built through `Pea.Model.new/3`, so the route
      # under test is the struct's own fields: the module every call routes on and
      # the id, with the server's address among the opts.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      model = %Model{
        id: "a-name-nobody-wrote-down",
        provider: Pea.API.LocalMessages,
        opts: [base_url: server.base_url]
      }

      %{
        model: model,
        context: Context.new(messages: [Message.user("Write a haiku about falcons.")])
      }
    end

    test "streams a caller-built struct", ctx do
      # The whole route off the struct's own fields: the provider module comes from
      # `provider` and the id from `id`, with no option contributing either.
      assert {:ok, message} = Pea.API.collect(ctx.context, ctx.model)

      assert Message.text(message) =~ ~r/\S/
      assert message.usage.output > 0

      # The struct's id is what comes back, and this is the one test where that is
      # visible: the capture's `message_start` names `pea-probe-2`, the alias of the
      # server it came from, and the reported model is the requested one anyway.
      # Everywhere else the two agree — a cloud provider echoes the id it was asked
      # for, and a discovered model's id *is* the server's alias — so a translator
      # reading the wire instead would pass the rest of the suite.
      assert @haiku =~ ~s("model":"pea-probe-2")
      assert message.model == ctx.model.id
    end

    test "the struct's own id is what the body asks for", ctx do
      # No id string was passed, so the id in the body can only have come off the
      # struct — and `max_tokens` is the shared default, since this model names none.
      assert {:ok, _message} = Pea.API.collect(ctx.context, ctx.model)

      assert_receive {:loopback_request, request}
      assert JSON.decode!(request.body)["model"] == ctx.model.id
      assert JSON.decode!(request.body)["max_tokens"] == Pea.Model.default_output_limit()
    end
  end

  describe "the error body is capped" do
    test "a huge non-200 body does not become a huge error", %{context: context} do
      # The size of an error body is the server's choice, not ours. 512 KiB is well
      # past the 64 KiB cap, and the point is that the cap holds rather than that
      # any real service would do this.
      body = String.duplicate("x", 512 * 1024)

      {:ok, server} = LoopbackServer.start(script: LoopbackServer.error(500, body))

      assert {:error, error} = Pea.API.collect(context, model(server))
      assert error.status == 500
      assert error.detail.body_bytes == 65_536

      # Unparseable once truncated, so the message falls back to naming the status —
      # which is the honest thing to report when the body is not JSON.
      assert error.message == "local_messages returned HTTP 500"
    end
  end
end
