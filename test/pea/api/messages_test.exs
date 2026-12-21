defmodule Pea.API.MessagesTest do
  @moduledoc """
  The one thing above the socket every Messages provider shares and none owns.

  Driven with `Pea.API.LocalMessages.Errors`, the vocabulary that ships with Pea. What a
  provider in another package adds is only the two things it passes — its vocabulary
  and its name — and `Pea.API.Anthropic.SharedWireTest` in that package's tests is
  where the two are compared.
  """
  use ExUnit.Case, async: true

  alias Pea.API.{Context, HTTP, LocalMessages, LoopbackServer, Messages}
  alias Pea.{Message, Model}

  doctest Pea.API.Messages

  describe "request/4" do
    test "posts the shared body with the base headers, then the provider's own" do
      {:ok, server} =
        LoopbackServer.start(script: LoopbackServer.sse("event: ping\ndata: {}\n\n"))

      model = Pea.Model.new(LocalMessages, "pea-probe-2", max_tokens: 64)
      context = Context.new(messages: [Message.user("hi")])
      url = server.base_url <> "/v1/messages"
      collect = fn _chunk, acc -> {:cont, acc} end

      assert {:ok, _acc} =
               context
               |> Messages.request(model, url, [{"authorization", "Bearer k1"}])
               |> HTTP.stream([], :none, collect)

      assert_receive {:loopback_request, request}

      assert request.method == "POST"
      assert request.path == "/v1/messages"

      assert List.keyfind(request.headers, "content-type", 0) ==
               {"content-type", "application/json"}

      assert List.keyfind(request.headers, "accept", 0) == {"accept", "text/event-stream"}
      assert List.keyfind(request.headers, "authorization", 0) == {"authorization", "Bearer k1"}
      assert JSON.decode!(request.body) == Messages.Body.build_body(context, model)

      assert {:ok, _acc} =
               context
               |> Messages.request(model, url, [])
               |> HTTP.stream([], :none, collect)

      assert_receive {:loopback_request, request}
      refute List.keyfind(request.headers, "authorization", 0)
    end
  end

  describe "http_error/3" do
    test "reads the code out of the body's error.type" do
      body = ~s({"error":{"type":"exceed_context_size_error","message":"too long"}})

      error = Messages.http_error(400, body, errors: LocalMessages.Errors, service: "X")

      assert error.type == :context_overflow
      assert error.status == 400
      assert error.provider_code == "exceed_context_size_error"
      assert error.message == "too long"
    end

    test "falls back to the status when the body did not parse" do
      error = Messages.http_error(503, "<html>", errors: LocalMessages.Errors, service: "X")

      assert error.type == :overloaded
      assert error.provider_code == nil
      assert error.message == "X returned HTTP 503"
    end

    test "a known code wins over the status" do
      body = ~s({"error":{"type":"exceed_context_size_error","message":"too long"}})

      error = Messages.http_error(500, body, errors: LocalMessages.Errors, service: "X")

      assert error.type == :context_overflow
    end

    test "a code and status with no type are a plain :http error" do
      body = ~s({"error":{"type":"authentication_error","message":"no"}})

      error = Messages.http_error(401, body, errors: LocalMessages.Errors, service: "X")

      assert error.type == :http
      assert error.provider_code == "authentication_error"
    end

    test "reports the body's size rather than the body, which may hold anything" do
      body = ~s({"error":{"type":"server_error","message":"boom"}})

      error = Messages.http_error(500, body, errors: LocalMessages.Errors, service: "X")

      assert error.detail == %{body_bytes: byte_size(body)}
    end

    test "reads a retry-after given in seconds into the detail, in milliseconds" do
      error =
        Messages.http_error(429, "",
          errors: LocalMessages.Errors,
          service: "X",
          headers: [{"content-type", "application/json"}, {"retry-after", " 12 "}]
        )

      assert error.detail == %{body_bytes: 0, retry_after_ms: 12_000}
    end

    test "a retry-after that is not a whole number of seconds leaves the detail alone" do
      for value <- ["Wed, 21 Oct 2015 07:28:00 GMT", "1.5", "-3", ""] do
        error =
          Messages.http_error(429, "",
            errors: LocalMessages.Errors,
            service: "X",
            headers: [{"retry-after", value}]
          )

        assert error.detail == %{body_bytes: 0}
      end
    end

    test "ignores the body's own code field, so a 200 with an error body is not an HTTP 400" do
      # llama.cpp puts the status in the body as an integer. Reading it would let a
      # body disagree with the response line and win.
      body = ~s({"error":{"code":400,"type":"exceed_context_size_error","message":"too big"}})

      error = Messages.http_error(200, body, errors: LocalMessages.Errors, service: "X")

      assert error.status == 200
    end

    test "an unrecognised type is carried raw rather than dropped" do
      body = ~s({"error":{"type":"some_new_error","message":"?"}})

      error = Messages.http_error(400, body, errors: LocalMessages.Errors, service: "X")

      assert error.type == :http
      assert error.provider_code == "some_new_error"
    end
  end

  describe "request_id/2" do
    test "reads the one named header, case-insensitively" do
      headers = [{"X-Request-Id", "from-a-proxy"}, {"Request-Id", "req-1"}]

      assert Messages.request_id(headers, "request-id") == "req-1"
      assert Messages.request_id(headers, "x-request-id") == "from-a-proxy"
      assert Messages.request_id(headers, nil) == nil
    end
  end

  describe "generated request_id/2" do
    defmodule Proxied do
      use Pea.API.Messages,
        name: "proxied",
        base_url: "http://127.0.0.1:8080",
        credentials: Pea.API.LocalMessages.Credentials,
        errors: Pea.API.LocalMessages.Errors,
        request_id_header: "request-id"
    end

    @headers [{"request-id", "req-1"}, {"x-request-id", "from-a-proxy"}, {"x-gw", "gw-1"}]

    setup do
      on_exit(fn -> Application.delete_env(:pea, Proxied) end)
    end

    test "is nil with no header set" do
      assert LocalMessages.request_id(Model.new(LocalMessages, "qwen3"), @headers) == nil
    end

    test "reads the header named in use" do
      assert Proxied.request_id(Model.new(Proxied, "qwen3"), @headers) == "req-1"
    end

    test "reads the header config names over the one in use" do
      Application.put_env(:pea, Proxied, request_id_header: "x-request-id")

      assert Proxied.request_id(Model.new(Proxied, "qwen3"), @headers) == "from-a-proxy"
    end

    test "reads the model's header over config" do
      Application.put_env(:pea, Proxied, request_id_header: "x-request-id")
      model = Model.new(Proxied, "qwen3", request_id_header: "x-gw")

      assert Proxied.request_id(model, @headers) == "gw-1"
    end
  end

  describe "__using__/1" do
    test "defines the provider from the options" do
      assert LocalMessages.name() == "local_messages"

      assert LocalMessages.url(Pea.Model.new(LocalMessages, "qwen3")) ==
               "http://127.0.0.1:8000/v1/messages"
    end
  end
end
