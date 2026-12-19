defmodule Pea.API.LlamaCpp.RequestTest do
  @moduledoc """
  The whole stack again, end to end over a socket — the third provider.

  The same claims `Pea.API.RequestTest` makes, made against the same
  `Pea.API.Request` with no changes to it, through this provider's own modules. That
  they hold for a provider with no catalog entry, no credentials and no request id is
  the finding.

  What is here and not there is the handful of things that are only true of this one:
  a request that carries no `authorization` header at all, no request id, and a
  pre-flight with nothing to refuse.

  The loopback server stands in for `llama-server` exactly as it stands in for any
  cloud service — the framing is a `content-type` and a body — so nothing in this file
  needs a model loaded, a socket bound on 8080, or `--jinja`.
  """

  use ExUnit.Case, async: true

  import Pea.Test.Clock

  alias Pea.{Content, Message, Model}
  alias Pea.API.{Context, Event}
  alias Pea.API.LoopbackServer
  alias Pea.Test.SSE

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"
  @tools_fixture "test/fixtures/llama_cpp_messages_haiku_tools.sse"
  @thinking_fixture "test/fixtures/llama_cpp_messages_haiku_thinking.sse"

  @error_fixture "test/fixtures/llama_cpp_error_401_invalid_key.json"

  # The bytes, read once at compile time rather than once per test. Twenty-odd tests
  # below want the same three captures, and every one of them was hitting the disk for
  # ~150 KB in total just to hand identical bytes to `LoopbackServer`. `@external_resource`
  # is what keeps a refreshed fixture from being silently compiled past.
  @external_resource @haiku_fixture
  @external_resource @tools_fixture
  @external_resource @thinking_fixture
  @external_resource @error_fixture

  @haiku File.read!(@haiku_fixture)
  @tools File.read!(@tools_fixture)
  @thinking File.read!(@thinking_fixture)
  @error_body File.read!(@error_fixture)

  # Paired with their names, so the loop that walks all three can still say which one
  # failed.
  @captures [{@haiku_fixture, @haiku}, {@tools_fixture, @tools}, {@thinking_fixture, @thinking}]

  setup do
    %{context: Context.new(messages: [Message.user("Write a haiku about falcons.")])}
  end

  # The `--alias` the probe server actually ran with, written out rather than built
  # through the provider so the id the assertions read is the id on the struct.
  defp model(opts \\ []) do
    struct!(%Model{id: "pea-probe-2", provider: Pea.API.LlamaCpp}, opts)
  end

  # Every request here is made with a model carrying the loopback server's address;
  # `opts` is what a test adds to or overrides on that model's `opts`, and `:model` is
  # the struct to start from when the id matters.
  defp start_stream(context, server, opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, model())
    opts = Keyword.merge([base_url: server.base_url], opts)

    Pea.API.stream(context, %{model | opts: opts})
  end

  defp drain(ref, acc \\ []) do
    receive do
      {:pea, ^ref, event} ->
        if Event.terminal?(event),
          do: Enum.reverse([event | acc]),
          else: drain(ref, [event | acc])
    after
      2_000 -> flunk("no terminal event within 2s; got #{length(acc)} events")
    end
  end

  # The usage the hand-built openings carry: an input count `message_delta` never
  # repeats, which is what the merge tests below read back.
  @opening_usage %{"input_tokens" => 11, "output_tokens" => 0}

  defp opening, do: SSE.opening(usage: @opening_usage)

  describe "the request, which is the part that differs most" do
    test "no credentials anywhere is a success, and sends no authorization header",
         %{context: context} do
      # The claim the whole provider rests on being usable. On the other two this is a
      # pre-flight `:missing_credentials` before a socket is opened; here the request
      # goes out bare, because a `llama-server` started without `--api-key` rejects
      # nothing and demanding a key would make Pea refuse a correct setup.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)

      assert {:ok, _message} = Pea.API.await(stream, 2_000)
      assert_received {:loopback_request, request}

      refute List.keyfind(request.headers, "authorization", 0)
      refute List.keyfind(request.headers, "x-api-key", 0)
    end

    test "a key that is present is sent as a bearer token", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} =
        start_stream(context, server,
          credentials: %Pea.API.LlamaCpp.Credentials{token: "secret-probe-key"}
        )

      assert {:ok, _message} = Pea.API.await(stream, 2_000)
      assert_received {:loopback_request, request}

      assert {"authorization", "Bearer secret-probe-key"} =
               List.keyfind(request.headers, "authorization", 0)

      # Both spellings work on a real server (probed), and only one is sent — a
      # request carrying two auth headers is what makes Anthropic answer 401 to a
      # perfectly good key, and there is no reason to learn that lesson twice.
      refute List.keyfind(request.headers, "x-api-key", 0)
    end

    test "it POSTs to /v1/messages, the endpoint --jinja mounts", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)
      {:ok, stream} = start_stream(context, server)

      assert {:ok, _message} = Pea.API.await(stream, 2_000)
      assert_received {:loopback_request, request}

      assert request.method == "POST"
      assert request.path == "/v1/messages"
    end

    test "no anthropic-version header rides along", %{context: context} do
      # The header the Anthropic HTTP module sends on every request, and the most
      # likely thing to have been copied across with the rest of the module. Harmless
      # if it were — llama-server tolerates it, probed — which is exactly why only a
      # test would catch it.
      {:ok, server} = LoopbackServer.start(body: @haiku)
      {:ok, stream} = start_stream(context, server)

      assert {:ok, _message} = Pea.API.await(stream, 2_000)
      assert_received {:loopback_request, request}

      refute List.keyfind(request.headers, "anthropic-version", 0)
      refute List.keyfind(request.headers, "anthropic-beta", 0)
      assert {"accept", "text/event-stream"} = List.keyfind(request.headers, "accept", 0)
    end

    test "the body carries the caller's model id verbatim and asks for a stream",
         %{context: context} do
      # This field is the whole of how a request reaches a model: `llama-server` reads
      # it, finds the child serving that id, and starts one if it has to. So the id has
      # to arrive spelled exactly as the caller wrote it — normalised on the way out, a
      # request goes to a different model or to none, and the answer is a 400
      # `invalid_request_error` naming an id nobody typed.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server, model: model(id: "some-alias"))

      assert {:ok, _message} = Pea.API.await(stream, 2_000)
      assert_received {:loopback_request, request}

      body = JSON.decode!(request.body)

      assert body["model"] == "some-alias"
      assert body["stream"] == true
      assert body["max_tokens"] == 4096
      assert [%{"role" => "user"}] = body["messages"]
    end
  end

  describe "replaying the captured response" do
    test "produces text events and a :message_end from real bytes", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert [{:text_start, 0} | rest] = events
      assert {:message_end, :stop, message} = List.last(events)

      deltas = for {:text_delta, 0, delta} <- rest, do: delta
      assert IO.iodata_to_binary(deltas) == Message.text(message)
      assert Message.text(message) =~ ~r/\S/

      assert {:text_end, 0, text} = Enum.at(events, -2)
      assert text == Message.text(message)
    end

    test "merges usage key-wise, keeping the input count message_delta drops",
         %{context: context} do
      # The counterpart of Anthropic's last-wins test, and it fails the other way. Here
      # message_delta carries *only* output_tokens, so a whole-object replace reports
      # input: 0 — and would pass every Anthropic test, since that wire repeats the
      # input count in both events.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)

      assert message.usage.input == 23
      assert message.usage.output == 31
      assert message.usage.cache_read == 3
      assert message.usage.cache_write == 0
    end

    test "the message is attributed to the caller's model, not the wire's", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server, model: model(id: "renamed-by-the-caller"))

      assert {:ok, message} = Pea.API.await(stream, 2_000)

      # The capture's own message_start says "pea-probe-2". A server restarted under a
      # different --alias must not relabel history.
      assert message.model == "renamed-by-the-caller"
      assert message.provider == "llama_cpp"
    end

    test "the request id is nil, because no header can supply one",
         %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)
      assert message.request_id == nil
    end

    test "a request-id header does NOT win here, unlike on the Anthropic path",
         %{context: context} do
      # The same bytes and the same translator, and the opposite outcome, because
      # `request_id/2` is the provider's own: Anthropic reads `request-id`, llama.cpp
      # reads no header by default. A proxy in front of the
      # server that adds the header changes nothing until the model sets
      # `:request_id_header`.
      {:ok, server} =
        LoopbackServer.start(
          body: @haiku,
          headers: [{"request-id", "req_from_a_proxy"}]
        )

      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)
      assert message.request_id == nil
    end

    test "is event-identical at every chunk size", %{context: context} do
      body = @haiku

      results =
        for chunk_size <- [1, 7, 512, :whole] do
          {:ok, server} = LoopbackServer.start(body: body, chunk_size: chunk_size)
          {:ok, stream} = start_stream(context, server)

          {chunk_size, drain(stream.ref)}
        end

      [{_size, baseline} | others] = results

      for {chunk_size, events} <- others do
        assert scrub(events) == scrub(baseline),
               "events differed at chunk_size #{inspect(chunk_size)}"
      end
    end

    test "assembles the captured tool call, whose id needs no rewriting", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @tools)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert {:message_end, :tool_use, message} = List.last(events)

      assert [%Content.ToolCall{} = call] = Message.tool_calls(message)
      assert call.id == "ExampleToolCall00000000000000000"
      assert call.name == "get_weather"
      assert call.arguments == %{"city" => "Melbourne"}

      # Unlike the Anthropic capture, the first fragment is real content — `{` — so
      # every one of them has to reach a subscriber for the concatenation to parse.
      fragments = for {:toolcall_delta, _index, fragment} <- events, do: fragment
      assert JSON.decode!(IO.iodata_to_binary(fragments)) == call.arguments
      assert hd(fragments) == "{"
    end

    test "interleaved blocks arrive in wire order, over a socket", %{context: context} do
      # The divergence that could have been fatal, asserted end to end rather than
      # against the translator alone: block 1 opens while block 0 is still streaming,
      # and the assembled content is still ordered by first appearance.
      {:ok, server} = LoopbackServer.start(body: @thinking)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert {:message_end, :stop, message} = List.last(events)
      assert [%Content.Thinking{} = thinking, %Content.Text{} = text] = message.content

      # The empty signature survives as an empty string rather than becoming nil, which
      # is what a replay of this turn sends back.
      assert thinking.signature == ""
      assert thinking.thinking =~ ~r/\S/
      assert text.text == "17 plus 25 equals 42."
    end

    test "a thinking block's events start before the text block's end", %{context: context} do
      # The interleaving as a *subscriber* sees it, which is the thing a caller
      # rendering a stream live has to cope with: text deltas begin arriving while the
      # thinking block is still open.
      {:ok, server} = LoopbackServer.start(body: @thinking)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      kinds = Enum.map(events, &elem(&1, 0))

      first_text = Enum.find_index(kinds, &(&1 == :text_delta))
      thinking_end = Enum.find_index(kinds, &(&1 == :thinking_end))

      assert first_text < thinking_end
    end

    test "the stop reason no capture contains still maps", %{context: context} do
      # `stop_reason: "max_tokens"` is what the probe server answered when the
      # generation hit `-n`, and it appears in none of the three captures — a fixture
      # can only be made of a response that was actually produced, and asking for a
      # truncated one is a fourth capture of nothing but truncation. So it is asserted
      # against a hand-built body instead. On a local server this is the *common*
      # terminal: a 1.7B model with a 4096-token window runs out of room far more often
      # than a frontier model does.
      body =
        SSE.events(
          opening() ++
            [
              SSE.text_delta("as far as it got"),
              %{"type" => "content_block_stop", "index" => 0},
              %{
                "type" => "message_delta",
                "delta" => %{"stop_reason" => "max_tokens"},
                "usage" => %{"output_tokens" => 4}
              },
              %{"type" => "message_stop"}
            ]
        )

      {:ok, server} = LoopbackServer.start(script: LoopbackServer.sse(body))
      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)

      assert message.stop_reason == :max_tokens
      assert Message.text(message) == "as far as it got"
    end

    test "every capture reaches exactly one terminal event", %{context: context} do
      for {fixture, body} <- @captures do
        {:ok, server} = LoopbackServer.start(body: body)
        {:ok, stream} = start_stream(context, server)

        assert 1 == Enum.count(drain(stream.ref), &Event.terminal?/1), fixture
      end
    end
  end

  describe "failure paths" do
    test "the captured 401 becomes an :http error with no request id", %{context: context} do
      # The whole error path for a secured server, from the committed fixture. There is
      # no request id to report and the field stays nil rather than being filled with
      # something that identifies nothing.
      body = @error_body

      {:ok, server} = LoopbackServer.start(status: 401, body: body)

      {:ok, stream} =
        start_stream(context, server, credentials: %Pea.API.LlamaCpp.Credentials{token: "wrong"})

      assert {:error, error} = Pea.API.await(stream, 2_000)

      assert error.type == :http
      assert error.status == 401
      assert error.provider_code == "authentication_error"
      assert error.message == "Invalid API Key"
      assert error.request_id == nil
    end

    test "an oversized prompt keeps the code and the message that explains it",
         %{context: context} do
      # 400 is two different things on this server, so the status says nothing and
      # the body's type is what decides. The message is the actionable half — it names
      # the window the server was started with, which is the number a caller got wrong.
      body =
        ~s|{"error":{"code":400,"message":"request (20009 tokens) exceeds the available context size (4096 tokens), try increasing it","type":"exceed_context_size_error","n_prompt_tokens":20009,"n_ctx":4096}}|

      {:ok, server} = LoopbackServer.start(status: 400, body: body)
      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)

      assert error.type == :context_overflow
      assert error.provider_code == "exceed_context_size_error"
      assert error.message =~ "context size (4096 tokens)"
    end

    test "a non-JSON body falls back to a message naming llama-server", %{context: context} do
      # What a reverse proxy in front of the server answers with. The fallback message
      # names llama-server on purpose: "HTTP 502" alone sends a reader looking at the
      # wrong machine.
      {:ok, server} =
        LoopbackServer.start(
          status: 502,
          body: "<html><body>Bad Gateway</body></html>",
          content_type: "text/html"
        )

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)

      assert error.type == :server_error
      assert error.status == 502
      assert error.provider_code == nil
      assert error.message =~ "llama_cpp returned HTTP 502"
    end

    test "a socket dying mid-stream is a :transport error with the partial",
         %{context: context} do
      body = SSE.events(opening() ++ [SSE.text_delta("cut short")])

      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, [{"content-type", "text/event-stream"}]},
            {:chunks, body, :whole},
            :abort
          ]
        )

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :transport
      assert Message.text(error.partial) == "cut short"
    end

    test "a final message_delta left unterminated by the close is still flushed",
         %{context: context} do
      # The flush path, on the wire where it costs the most. There is no `ping` here to
      # have proven the connection alive, and message_delta carries both the stop reason
      # and the only output token count that is not zero — so losing it reports a
      # complete response as `:truncated`, "ended without a stop reason".
      body =
        SSE.events(
          opening() ++
            [SSE.text_delta("all of the answer"), %{"type" => "content_block_stop", "index" => 0}]
        ) <>
          String.trim_trailing(
            SSE.events([
              %{
                "type" => "message_delta",
                "delta" => %{"stop_reason" => "end_turn"},
                "usage" => %{"output_tokens" => 19}
              }
            ]),
            "\n\n"
          )

      {:ok, server} = LoopbackServer.start(script: LoopbackServer.sse(body))
      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)

      assert message.stop_reason == :stop
      assert Message.text(message) == "all of the answer"
      assert message.usage.output == 19

      # And the input count from message_start is still there, which is the key-wise
      # merge and the flush both holding at once.
      assert message.usage.input == 11
    end

    test "a response that ends without a stop reason is truncated, not done",
         %{context: context} do
      {:ok, server} =
        LoopbackServer.start(
          script: LoopbackServer.sse(SSE.events(opening() ++ [SSE.text_delta("no end")]))
        )

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :truncated
      assert Message.text(error.partial) == "no end"
    end

    test "the whole non-streaming JSON document is a :protocol error, not an empty success",
         %{context: context} do
      # `stream: true` is always sent, so this is a server answering something else —
      # and to an SSE decoder one JSON document is zero events, which is the failure
      # that looks most like a success.
      {:ok, server} =
        LoopbackServer.start(
          script: LoopbackServer.sse(~s({"id":"chatcmpl-abc","content":[{"type":"text"}]}))
        )

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :protocol
    end
  end

  describe "cancellation" do
    test "terminates promptly against a server that has stalled", %{context: context} do
      # Worth having on this provider specifically: there is no `ping`, so a stalled
      # llama-server sends nothing at all and the only thing that ends the wait is the
      # cancel or the timeout.
      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, [{"content-type", "text/event-stream"}]},
            {:chunks, SSE.events(opening()), :whole},
            :hang
          ]
        )

      {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)

      {_, elapsed} =
        timed(fn ->
          :ok = Pea.API.cancel(stream)
          assert {:error, error} = Pea.API.await(stream, 1_000)
          assert error.type == :aborted
        end)

      assert elapsed < 50, "cancel took #{elapsed}ms"
    end
  end

  describe "pre-flight, where this provider has the fewest ways to fail" do
    test "an empty environment is not a pre-flight failure", %{context: context} do
      # Stated against the real seam rather than against Credentials.resolve/0: this is
      # the call that returns `{:error, %Pea.Error{type: :missing_credentials}}` for
      # both other providers, and returning it here would make Pea refuse a correctly
      # configured local server.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      assert {:ok, stream} = start_stream(context, server)
      assert {:ok, _message} = Pea.API.await(stream, 2_000)
    end

    test "a :base_url in the model's opts routes the socket away from the default port",
         %{context: context} do
      # The rung of the precedence chain that matters most on this provider and least
      # on the other two: llama-server's default address is a real address, so a second
      # server on the same host is a model whose `opts` carry its `:base_url`. Asserted
      # through the socket rather than through `url/1`, which the doctests cover.
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} =
        Pea.API.stream(context, model(opts: [base_url: server.base_url]))

      assert {:ok, message} = Pea.API.await(stream, 2_000)
      assert message.provider == "llama_cpp"

      assert_received {:loopback_request, request}
      assert request.path == "/v1/messages"
    end
  end

  defp scrub(events) do
    Enum.map(events, fn
      {:message_end, stop_reason, message} -> {:message_end, stop_reason, scrub_message(message)}
      {:error, kind, message, error} -> {:error, kind, scrub_message(message), error.type}
      other -> other
    end)
  end

  defp scrub_message(message), do: %{message | timestamp: nil, request_id: nil}
end
