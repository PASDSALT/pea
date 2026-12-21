defmodule Pea.API.RequestTest do
  @moduledoc """
  The whole stack, end to end over a socket.

  Finch, the SSE decoder, the translator and the request process, exercised
  together against `Pea.API.LoopbackServer` with real captured bytes. The units
  below have their own tests; what is checked here is the claims that only exist
  once they are composed — that chunk boundaries are invisible, that exactly one
  terminal event arrives on every path, and that a cancel takes effect immediately
  rather than at the next chunk.

  These are claims about `Pea.API.Request`, and every one of them needs a provider
  to be made against at all. llama.cpp is that provider because it needs no
  credentials, so nothing here depends on an environment. A provider package makes
  the same claims on its own wire — `Pea.API.Bedrock.RequestTest` on the
  eventstream framing — with no changes to the code under test.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Pea.Test.Clock

  alias Pea.{Content, Message, Model}
  alias Pea.API.Context
  alias Pea.API.Event
  alias Pea.API.LoopbackServer
  alias Pea.Test.SSE

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"
  @tools_fixture "test/fixtures/llama_cpp_messages_haiku_tools.sse"
  @error_fixture "test/fixtures/llama_cpp_error_401_invalid_key.json"

  @external_resource @haiku_fixture
  @external_resource @tools_fixture
  @external_resource @error_fixture

  @haiku File.read!(@haiku_fixture)
  @tools File.read!(@tools_fixture)
  @error_body File.read!(@error_fixture)

  # The `--alias` the probe server ran with, so the model each request names and
  # the model the recorded message reports are the same one.
  @model "pea-probe-2"

  # What the two captures say they cost, per `message_start` and the final
  # `message_delta`, asserted exactly so a usage that arrived on only one of the
  # two events would show.
  @haiku_input 23
  @haiku_output 31

  # A provider that refuses pre-flight. `Pea.API.LocalMessages` cannot: an empty
  # environment is its ordinary case. Everything but `credentials/1` is delegated to
  # `Pea.API.LocalMessages`, so what this pins is the request path's handling of the
  # refusal and nothing else.
  defmodule Refusing do
    @behaviour Pea.API.Provider

    @impl true
    def name, do: "refusing"

    @impl true
    def credentials(_model) do
      {:error, Pea.Error.new(:missing_credentials, message: "no credentials, by design")}
    end

    @impl true
    defdelegate request(context, model, credentials), to: Pea.API.LocalMessages

    @impl true
    defdelegate decoder(model), to: Pea.API.LocalMessages

    @impl true
    defdelegate translator(model), to: Pea.API.LocalMessages

    @impl true
    defdelegate request_id(model, headers), to: Pea.API.LocalMessages

    @impl true
    defdelegate http_error(status, headers, body), to: Pea.API.LocalMessages
  end

  setup do
    %{context: Context.new(messages: [Message.user("Write a haiku about falcons.")])}
  end

  defp start_stream(context, server, opts \\ []) do
    Pea.API.stream(
      context,
      Model.new(Pea.API.LocalMessages, @model, [base_url: server.base_url] ++ opts)
    )
  end

  # Drains one stream's events to a list, stopping at the terminal one. Not a helper
  # in lib: a real owner accumulates what it cares about, and collecting everything
  # is a testing concern.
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

  describe "replaying a captured response" do
    test "produces the haiku as text events and a :message_end", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert [{:text_start, 0} | rest] = events
      assert {:message_end, :stop, message} = List.last(events)

      # The deltas concatenate to exactly the text the message ends up carrying —
      # which is the property a subscriber accumulating deltas depends on.
      deltas = for {:text_delta, 0, delta} <- rest, do: delta
      assert IO.iodata_to_binary(deltas) == Message.text(message)
      assert Message.text(message) =~ ~r/\S/

      assert {:text_end, 0, text} = Enum.at(events, -2)
      assert text == Message.text(message)
    end

    test "carries usage through to the terminal message", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)

      assert {:ok, message} = Pea.API.await(stream, 2_000)

      # Input arrives on message_start and output on the final message_delta, so a
      # request that read only one of the two would report half a bill.
      assert message.usage.input == @haiku_input
      assert message.usage.output == @haiku_output
      assert message.model == @model
    end

    test "is event-identical at every chunk size", %{context: context} do
      results =
        for chunk_size <- [1, 7, 512, :whole] do
          {:ok, server} = LoopbackServer.start(body: @haiku, chunk_size: chunk_size)
          {:ok, stream} = start_stream(context, server)

          {chunk_size, drain(stream.ref)}
        end

      # The point of the whole buffering design: event boundaries and chunk
      # boundaries are unrelated, and no caller should ever be able to tell how the
      # bytes were delivered.
      [{_size, baseline} | others] = results

      for {chunk_size, events} <- others do
        assert scrub(events) == scrub(baseline),
               "events differed at chunk_size #{inspect(chunk_size)}"
      end
    end

    test "assembles a tool call with parsed arguments", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @tools)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert {:message_end, :tool_use, message} = List.last(events)
      assert [%Content.ToolCall{} = call] = Message.tool_calls(message)
      assert call.name == "get_weather"
      assert call.arguments == %{"city" => "Melbourne"}

      # Fragments on the way, one parsed map at the end. A subscriber wanting live
      # partial parsing has the fragments; one that doesn't gets the map. The block
      # index is whatever the capture used — this model opens a thinking block first,
      # so the tool call is not at 0 — and the index the fragments carry is the index
      # the end event carries.
      assert {:toolcall_end, index, ^call} = Enum.at(events, -2)
      fragments = for {:toolcall_delta, ^index, fragment} <- events, do: fragment
      assert JSON.decode!(IO.iodata_to_binary(fragments)) == call.arguments
    end
  end

  describe "cancellation" do
    test "terminates the stream promptly on a server that has stalled", %{context: context} do
      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, SSE.headers()},
            {:chunks, SSE.events(SSE.opening()), :whole},
            :hang
          ]
        )

      {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)

      # A stalled server is the case that matters: the HTTP child is blocked inside
      # Finch with no chunk coming, so a single-process design would not notice this
      # cancel until the 30s receive timeout fired.
      {_, elapsed} =
        timed(fn ->
          :ok = Pea.API.cancel(stream)
          assert {:error, error} = Pea.API.await(stream, 1_000)
          assert error.type == :aborted
        end)

      assert elapsed < 50, "cancel took #{elapsed}ms"
    end

    test "still delivers the tokens that arrived before it", %{context: context} do
      frames = SSE.events(SSE.opening() ++ [SSE.text_delta("half an ans")])

      {:ok, server} =
        LoopbackServer.start(
          script: [{:status, 200, SSE.headers()}, {:chunks, frames, :whole}, :hang]
        )

      {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)

      assert_receive {:pea, ref, {:text_delta, 0, "half an ans"}} when ref == stream.ref, 2_000
      :ok = Pea.API.cancel(stream)

      assert {:error, error} = Pea.API.await(stream, 1_000)

      # Cancellation is not a reason to throw away tokens already paid for.
      assert error.type == :aborted
      assert Message.text(error.partial) == "half an ans"
      assert error.partial.stop_reason == :aborted
    end

    test "a request killed outright takes the socket with it", %{context: context} do
      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, SSE.headers()},
            {:chunks, SSE.events(SSE.opening()), :whole},
            :hang
          ]
        )

      {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)
      http_monitor = watch_http_child(stream)

      # A kill, not a cancel: nothing in this process runs on this path, so the link is
      # the only thing that can close the connection. Without it the child stays
      # blocked inside Finch for the length of a generation nobody is reading and the
      # account is still paying for.
      Process.exit(stream.pid, :kill)

      assert_receive {:DOWN, ^http_monitor, :process, _pid, _reason}, 1_000
    end

    test "a request that raises mid-chunk closes it too", %{context: context} do
      {:ok, server} =
        LoopbackServer.start(
          script: [
            {:status, 200, SSE.headers()},
            {:chunks, SSE.events(SSE.opening()), :whole},
            :hang
          ]
        )

      {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)
      http_monitor = watch_http_child(stream)

      # Stands in for the bug this is really about: an exception raised while handling a
      # chunk — in a decoder, a translator, anywhere below handle_info/2 — which ends
      # the request with no terminal event and nothing having run kill_http/1. The exit
      # reason is abnormal, so the same link carries it down to the child.
      # capture_log/1 only to keep the crash report out of the suite's output — what
      # is asserted is that the request died and took the child with it.
      request_monitor = stream.monitor

      capture_log(fn ->
        send(stream.pid, {:http, stream.ref, {:data, :not_a_binary}})

        # The request died of an exception rather than a terminal event — the one
        # failure the event vocabulary cannot report, which is why the handle carries
        # a monitor at all — and the child went with it.
        assert_receive {:DOWN, ^request_monitor, :process, _pid, reason}, 1_000
        refute reason == :normal

        assert_receive {:DOWN, ^http_monitor, :process, _pid, _reason}, 1_000
      end)
    end

    test "is idempotent and safe once the stream has finished", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      assert {:ok, _message} = Pea.API.await(stream, 2_000)

      assert :ok = Pea.API.cancel(stream)
      assert :ok = Pea.API.cancel(stream)

      # And no second terminal event turns up as a result.
      refute_receive {:pea, _ref, _event}, 50
    end
  end

  describe "failure paths" do
    test "a captured 401 becomes an :http error with the provider's code", %{context: context} do
      {:ok, server} = LoopbackServer.start(script: LoopbackServer.error(401, @error_body))

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :http
      assert error.status == 401
      assert error.provider_code == "authentication_error"

      # The service's own words, not a message Pea made up: this is what a human
      # reading the log needs, even though nothing branches on it.
      assert error.message == "Invalid API Key"

      # llama-server sends no request id header, and the provider says so with `nil`
      # rather than inventing one from the body.
      assert error.request_id == nil
    end

    test "an :http error carries the request id from the model's request_id_header", %{
      context: context
    } do
      script =
        LoopbackServer.error(401, @error_body,
          request_id: "req-7",
          request_id_header: "x-request-id"
        )

      {:ok, server} = LoopbackServer.start(script: script)

      model =
        Model.new(Pea.API.LocalMessages, @model,
          base_url: server.base_url,
          request_id_header: "x-request-id"
        )

      {:ok, stream} = Pea.API.stream(context, model)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :http
      assert error.request_id == "req-7"
    end

    test "a 400 for an oversized prompt keeps its code and classifies the overflow", %{
      context: context
    } do
      body =
        JSON.encode!(%{
          "error" => %{
            "type" => "exceed_context_size_error",
            "message" => "the request exceeds the available context size (4096 tokens)",
            "code" => 400
          }
        })

      {:ok, server} = LoopbackServer.start(script: LoopbackServer.error(400, body))

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      # The type is what the compactor acts on. The wire string is kept for the log.
      assert error.type == :context_overflow
      assert error.status == 400
      assert error.provider_code == "exceed_context_size_error"
      assert error.message =~ "context size"
    end

    test "a socket dying mid-stream is a :transport error with the partial", %{context: context} do
      frames = SSE.events(SSE.opening() ++ [SSE.text_delta("cut short")])

      {:ok, server} =
        LoopbackServer.start(
          script: [{:status, 200, SSE.headers()}, {:chunks, frames, :whole}, :abort]
        )

      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :transport
      assert Message.text(error.partial) == "cut short"
    end

    test "a mid-stream error event after a 200 takes the type of its code", %{context: context} do
      frames =
        SSE.events(SSE.opening()) <>
          SSE.error_event("server_error", "the model stopped responding")

      {:ok, server} = LoopbackServer.start(body: frames)
      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)

      # A 200 that fails halfway. Same types as the non-200 path, so a caller
      # matching on the type needn't care which one it got.
      assert error.type == :server_error
      assert error.provider_code == "server_error"
      assert error.message == "the model stopped responding"
    end

    test "a response that ends without message_stop is truncated, not done", %{context: context} do
      frames = SSE.events(SSE.opening() ++ [SSE.text_delta("no stop event follows")])

      {:ok, server} = LoopbackServer.start(body: frames)
      {:ok, stream} = start_stream(context, server)

      assert {:error, error} = Pea.API.await(stream, 2_000)
      assert error.type == :truncated
      assert Message.text(error.partial) == "no stop event follows"
    end
  end

  describe "the content timeout" do
    test "ends a stream that sends only pings with a :timeout", %{context: context} do
      ping = SSE.event(%{"type" => "ping"})
      pings = List.duplicate([{:sleep, 20}, {:chunks, ping, :whole}], 50)

      {:ok, server} =
        LoopbackServer.start(
          script:
            [
              {:status, 200, SSE.headers()},
              {:chunks, SSE.events(SSE.opening() ++ [SSE.text_delta("then pings")]), :whole}
            ] ++ List.flatten(pings) ++ [:hang]
        )

      {:ok, stream} = start_stream(context, server, content_timeout: 100)

      {result, elapsed} = timed(fn -> Pea.API.await(stream, 2_000) end)

      assert {:error, %Pea.Error{type: :timeout, partial: %Message.Assistant{}} = error} = result
      assert Message.text(error.partial) == "then pings"
      assert elapsed < 500, "timeout took #{elapsed}ms"
    end

    test "restarts on every event", %{context: context} do
      deltas = for word <- ~w(one two three four five), do: SSE.text_delta(word)

      steps =
        Enum.flat_map(deltas, fn delta -> [{:sleep, 60}, {:chunks, SSE.event(delta), :whole}] end)

      {:ok, server} =
        LoopbackServer.start(
          script:
            [{:status, 200, SSE.headers()}, {:chunks, SSE.events(SSE.opening()), :whole}] ++
              steps ++ [{:chunks, SSE.events(SSE.closing()), :whole}, :close]
        )

      {:ok, stream} = start_stream(context, server, content_timeout: 150)

      assert {:ok, message} = Pea.API.await(stream, 2_000)
      assert Message.text(message) == "onetwothreefourfive"
    end
  end

  describe "the monitor in the handle" do
    test "await/2 flushes it, leaving a clean mailbox", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      assert {:ok, _message} = Pea.API.await(stream, 2_000)

      # The request process exits :normal right after its terminal event, so
      # without the demonitor(:flush) in await/2 every collect/2 would leave a
      # stray :DOWN behind for the caller to trip over later.
      refute_receive {:DOWN, _monitor, :process, _pid, _reason}, 100
    end

    test "a caller draining events itself is left the :DOWN", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      _events = drain(stream.ref)

      # Documented in Pea.API.Stream rather than fixed: the :DOWN is the only way to
      # learn about a process that died *without* terminating the stream, so it
      # can't be suppressed for subscribers who receive events directly. The
      # session's gen_statem is exactly such a subscriber.
      assert_receive {:DOWN, monitor, :process, _pid, :normal}, 500
      assert monitor == stream.monitor
    end
  end

  describe "pre-flight failures, before anything is sent" do
    test "absent credentials are returned, not streamed", %{context: context} do
      # No server: a refusal that reached the socket would fail on the connection
      # instead, and the assertion is that it never gets that far.
      assert {:error, error} =
               Pea.API.stream(
                 context,
                 Model.new(Refusing, @model, base_url: "http://127.0.0.1:1")
               )

      assert error.type == :missing_credentials
      refute_receive {:pea, _ref, _event}, 50
    end
  end

  describe "the owner" do
    test "a dying owner cancels the generation", %{context: context} do
      {:ok, server} = LoopbackServer.start(script: [{:status, 200, SSE.headers()}, :hang])

      test_process = self()

      # The owner has to be a process other than this one for its death to be
      # observable at all, so it starts the generation and hands the handle back. The
      # request is a child of `Pea.API.RequestSupervisor` rather than of the owner, so
      # nothing but the monitor in `init/1` connects the two lifetimes — which is
      # precisely the claim.
      owner =
        spawn(fn ->
          {:ok, stream} = start_stream(context, server, receive_timeout: 30_000)
          send(test_process, {:started, stream})

          receive do: (:never -> :ok)
        end)

      assert_receive {:started, stream}, 1_000

      # Our own monitor: the one in the handle belongs to the owner, which is about to
      # take it to the grave.
      monitor = Process.monitor(stream.pid)

      Process.exit(owner, :kill)

      # Nobody is left to read the response, so there is no reason to keep paying for
      # it — and the server here never sends another byte, so only the owner's death
      # can end this.
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 1_000
    end
  end

  describe "exactly one terminal event" do
    test "a normal stream sends one, and nothing after it", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku)

      {:ok, stream} = start_stream(context, server)
      events = drain(stream.ref)

      assert 1 == Enum.count(events, &Event.terminal?/1)

      # The process stops with the terminal event, which is what makes a second one
      # unrepresentable rather than merely unlikely.
      assert_receive {:DOWN, monitor, :process, _pid, :normal} when monitor == stream.monitor,
                     1_000

      refute_receive {:pea, _ref, _event}, 50
    end

    test "a cancel racing the end of the stream still yields exactly one", %{context: context} do
      {:ok, server} = LoopbackServer.start(body: @haiku, chunk_size: 1)

      {:ok, stream} = start_stream(context, server)

      # Unsynchronised on purpose: whichever of the two wins, the subscriber sees
      # one terminal event and not two.
      :ok = Pea.API.cancel(stream)

      assert {:error_or_ok, 1} =
               {:error_or_ok, Enum.count(drain_all(stream.ref), &Event.terminal?/1)}
    end
  end

  # Monitors the process doing the HTTP, which is the only way to observe from outside
  # that the connection went away. It is absent from `Pea.API.Stream` by design:
  # nothing above the request has any business addressing it, and what these tests
  # check is precisely that nobody has to. Safe to read straight after start_link/1,
  # since the socket is opened in a handle_continue that runs before any message.
  defp watch_http_child(stream) do
    stream.pid |> :sys.get_state() |> Map.fetch!(:http_pid) |> Process.monitor()
  end

  # Collects until the mailbox is quiet, rather than stopping at the first terminal
  # event — the only way to observe a second one if it existed.
  defp drain_all(ref, acc \\ []) do
    receive do
      {:pea, ^ref, event} -> drain_all(ref, [event | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  # Timestamps and request ids differ per run, so whole-message comparison across
  # chunk sizes needs them out of the way.
  defp scrub(events) do
    Enum.map(events, fn
      {:message_end, stop_reason, message} -> {:message_end, stop_reason, scrub_message(message)}
      {:error, kind, message, error} -> {:error, kind, scrub_message(message), error.type}
      other -> other
    end)
  end

  defp scrub_message(message) do
    %{message | timestamp: nil, request_id: nil}
  end
end
