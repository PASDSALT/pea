defmodule Pea.API.LocalMessagesTest do
  @moduledoc """
  The facade's own decisions for `Pea.API.LocalMessages`.

  Most of the seam is covered generically in `Pea.API.ProviderTest`, which loops
  every built-in provider. What is here is what is specific to this provider —
  credentials are optional, there is no request id header by default, the
  `anthropic-version` header is sent, and the shared Messages translator reads
  captured local server bytes unmodified.

  The `http_error/3` mappings live in `Pea.API.LocalMessages.ErrorsTest`, next
  to the probed bodies they came from.
  """

  use ExUnit.Case, async: true

  use Pea.API.Provider.ConformanceTest,
    provider: Pea.API.LocalMessages,
    captures: [
      "test/fixtures/llama_cpp_messages_haiku.sse",
      "test/fixtures/llama_cpp_messages_haiku_tools.sse",
      "test/fixtures/llama_cpp_messages_haiku_thinking.sse"
    ],
    errors: Pea.API.LocalMessages.Errors,
    credentials_required: false

  alias Pea.API.{Context, LocalMessages}
  alias Pea.API.Provider.ConformanceTest
  alias Pea.Model

  doctest Pea.API.LocalMessages

  @capture "test/fixtures/llama_cpp_messages_haiku.sse"
  @tools "test/fixtures/llama_cpp_messages_haiku_tools.sse"
  @thinking "test/fixtures/llama_cpp_messages_haiku_thinking.sse"

  # Built by hand rather than through the provider, so the id the assertions read is
  # the one written here. It is the `--alias` the probe server ran with.
  defp model(opts \\ []) do
    struct!(%Model{id: "pea-probe-2", provider: LocalMessages}, opts)
  end

  defp context, do: Context.new(messages: [Pea.Message.user("hi")])

  describe "provenance" do
    test "a model names this module, which is what a call is routed by" do
      assert model().provider == LocalMessages
    end

    test "it names itself for the entry log" do
      assert LocalMessages.name() == "local_messages"
    end
  end

  describe "request/3" do
    test "defaults to Splash's local address rather than a cloud host" do
      # A `url` borrowed from a cloud provider would send a local request, with a
      # local model id and a `Bearer` token from PEA_LOCAL_MESSAGES_API_KEY, to that
      # provider's host.
      %{url: url} =
        LocalMessages.request(context(), model(), %LocalMessages.Credentials{token: nil})

      assert url == "http://127.0.0.1:8000/v1/messages"
      refute url =~ "anthropic"
    end

    test "streams from Splash without credentials and preserves the served model ID" do
      model = Model.new(LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
      assert {:ok, nil} = LocalMessages.credentials(model)
      request = LocalMessages.request(context(), model, nil)
      assert request.url == "http://127.0.0.1:8000/v1/messages"
      assert {"anthropic-version", "2023-06-01"} in request.headers
      refute List.keymember?(request.headers, "authorization", 0)
      assert %{"stream" => true, "model" => id} = JSON.decode!(request.body)
      assert id == model.id
    end

    test "accepts another Messages server and optional bearer token" do
      credentials = %LocalMessages.Credentials{token: "local-key"}

      model =
        Model.new(LocalMessages, "qwen3-8b",
          base_url: "http://localhost:8080/",
          credentials: credentials
        )

      assert {:ok, ^credentials} = LocalMessages.credentials(model)
      request = LocalMessages.request(context(), model, credentials)
      assert request.url == "http://localhost:8080/v1/messages"
      assert {"authorization", "Bearer local-key"} in request.headers
    end
  end

  describe "http_error/3" do
    test "hands the headers on, so a retry-after reaches the error" do
      error = LocalMessages.http_error(429, [{"retry-after", "3"}], "")

      assert error.detail == %{body_bytes: 0, retry_after_ms: 3_000}
    end
  end

  describe "credentials/1" do
    test "no credentials resolves rather than failing" do
      assert {:ok, nil} = LocalMessages.credentials(model())
    end

    test "a struct that is present is still used" do
      given = %LocalMessages.Credentials{token: "k1"}

      assert {:ok, ^given} = LocalMessages.credentials(model(opts: [credentials: given]))
    end
  end

  describe "request_id/2" do
    setup do
      %{model: Model.new(LocalMessages, "qwen3-8b")}
    end

    test "is nil, because a local server sends no such header by default", %{model: model} do
      # Probed: a 200 from /v1/messages carries content-type and keep-alive, and
      # nothing identifying the request.
      assert LocalMessages.request_id(model, []) == nil
      assert LocalMessages.request_id(model, [{"content-type", "text/event-stream"}]) == nil
    end

    test "does not read the other providers' headers", %{model: model} do
      # The failure this prevents is subtle rather than loud: a value that is right in
      # shape and names nothing, sitting in the field a provider's support asks for.
      headers = [{"request-id", "req_011CSHo"}, {"x-amzn-requestid", "abc-123"}]

      assert LocalMessages.request_id(model, headers) == nil
    end

    test "and does not fall back to the body's chatcmpl id", %{model: model} do
      # There is one — `chatcmpl-...` in message_start — and it is deliberately not
      # used, since request_id/2 only ever reads headers. Asserted over the real bytes
      # so a future "helpful" body-sniffing change fails here.
      assert @capture |> File.read!() |> String.contains?("chatcmpl-")
      assert LocalMessages.request_id(model, []) == nil
    end
  end

  describe "the Messages translator on local server bytes" do
    test "the plain capture decodes to a done with text and usage" do
      {events, message} = replay(@capture)

      assert {:message_end, :stop, ^message} = List.last(events)
      assert message.stop_reason == :stop
      assert [%Pea.Content.Text{text: text}] = message.content
      assert text != ""

      # Usage arrives split across message_start and message_delta exactly as on the
      # Anthropic path, and merge_usage/2 is a key-wise Map.merge — which is why
      # llama.cpp's message_delta carrying *only* output_tokens costs nothing.
      assert message.usage.input > 0
      assert message.usage.output > 0
    end

    test "the model id on the message is the caller's, not the server's" do
      # llama-server echoes whatever --alias it was started with. The message is
      # attributed from the %Model{} rather than from the wire, so a server renamed
      # under a running application does not silently relabel history.
      {_events, message} = replay(@capture, model(id: "renamed-by-the-caller"))

      assert message.model == "renamed-by-the-caller"
      assert message.provider == "local_messages"
    end

    test "a tool call arrives with an id and incrementally-streamed arguments" do
      # The two things that would have made a shared translator a lie, and both are
      # absent: llama.cpp puts an `id` on content_block_start, and streams arguments
      # as input_json_delta rather than in one piece. So there is no id to synthesise
      # and no whole-arguments branch.
      {events, message} = replay(@tools)

      assert message.stop_reason == :tool_use
      assert [call] = Pea.Message.tool_calls(message)
      assert call.id != nil and call.id != ""
      assert call.name == "get_weather"
      assert is_map(call.arguments)

      # More than one delta for the arguments, which is the incremental claim stated
      # over the events rather than over the assembled result.
      deltas = for {:toolcall_delta, _index, delta} <- events, do: delta
      assert length(deltas) > 1
    end

    test "interleaved content blocks come back in wire order" do
      # The one real divergence the probe found: llama.cpp opens block 1 before block
      # 0 stops. Translator.open/4 keys state.blocks by the wire index and assigns its
      # own ordinal, so the assembled content is ordered by first appearance — which
      # was luck rather than foresight until this test.
      {_events, message} = replay(@thinking)

      assert [%Pea.Content.Thinking{}, %Pea.Content.Text{}] = message.content
    end

    test "a signature of \"\" round-trips as an empty string, not as absent" do
      # llama-server sends signature_delta with an empty payload where Anthropic sends
      # a real signature. Probed: both "" and an omitted signature are accepted by the
      # API on a replay, so nothing is fixed up — but the value has to survive as what
      # arrived rather than becoming nil, which is what Pea.Session's fold preserves.
      {_events, message} = replay(@thinking)

      assert [%Pea.Content.Thinking{signature: signature} | _rest] = message.content
      assert signature == ""
    end

    test "every capture reaches a terminal done, fed one byte at a time" do
      for path <- [@capture, @tools, @thinking] do
        {events, _message} = replay(path)

        assert match?({:message_end, _reason, _message}, List.last(events)),
               "#{path} did not reach a terminal done"
      end
    end
  end

  # Byte at a time through the collaborators this provider names — see
  # `Pea.API.Provider.ConformanceTest.replay/2` for why that is the only way this is worth testing.
  defp replay(path, given \\ nil) do
    ConformanceTest.replay(given || model(), path)
  end
end
