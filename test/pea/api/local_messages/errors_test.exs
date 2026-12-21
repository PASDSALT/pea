defmodule Pea.API.LocalMessages.ErrorsTest do
  @moduledoc """
  Every mapping here is backed by a body a real `llama-server` sent.

  The bodies are quoted inline rather than kept as fixtures because they are
  one line each and the value is in seeing the shape next to the assertion — in
  particular that `code` is an integer, which is the one field a reader coming from
  Anthropic's error object would guess wrong. The 401 *is* a committed fixture,
  as the error body a decoder is shown rejecting.

  The two `invalid_request_error` bodies came off a different build — b1-0b1bad1 —
  because they are what a server says about the `model` field it routes on, and that
  needed a server with a directory of models behind it. See
  `Pea.API.LocalMessages.RouterLiveTest` for how it was started.
  """

  use ExUnit.Case, async: true

  alias Pea.API.LocalMessages
  alias Pea.API.LocalMessages.Errors

  doctest Pea.API.LocalMessages.Errors

  # Probed against llama-server b10330: the body, the type it maps to, and the
  # status. The `|`
  # sigil delimiter rather than `(`, because two of these messages contain
  # parentheses and Elixir does not nest-count them inside a sigil.
  @probed [
    {~s|{"error":{"message":"Invalid API Key","type":"authentication_error","code":401}}|, :http,
     401},
    {~s|{"error":{"message":"File Not Found","type":"not_found_error","code":404}}|, :http, 404},
    {~s|{"error":{"code":500,"message":"[json.exception.parse_error.101] parse error","type":"server_error"}}|,
     :server_error, 500},
    {~s|{"error":{"code":400,"message":"request (20009 tokens) exceeds the available context size (4096 tokens), try increasing it","type":"exceed_context_size_error","n_prompt_tokens":20009,"n_ctx":4096}}|,
     :context_overflow, 400},
    # A server asked for a model it has no entry for, and one it has been told not to
    # load. Two provocations, one type, both worth quoting: this is how a wrong id
    # comes back from a server that routes on the body's `model` field.
    {~s|{"error":{"code":400,"message":"model 'nope' not found","type":"invalid_request_error"}}|,
     :http, 400},
    {~s|{"error":{"code":400,"message":"model is not loaded","type":"invalid_request_error"}}|,
     :http, 400}
  ]

  describe "parse/1" do
    test "maps every probed type Pea acts on, and nothing else" do
      for {body, expected, _status} <- @probed do
        %{"error" => %{"type" => type}} = JSON.decode!(body)

        case expected do
          :http -> assert Errors.parse(type) == nil
          mapped -> assert Errors.parse(type) == mapped
        end
      end
    end

    test "an unrecognised type is nil" do
      # The string comes from whatever build of llama-server happens to be on the
      # port, so the set is not something a version pin bounds.
      assert Errors.parse("some_future_error") == nil
    end

    test "nil in, nil out, for a body that had no type at all" do
      assert Errors.parse(nil) == nil
    end
  end

  describe "parse/1 on the probed types" do
    test "maps each to its Pea type, and a type with none to nil" do
      for {body, expected, _status} <- @probed do
        %{"error" => %{"type" => raw}} = JSON.decode!(body)

        assert Errors.parse(raw) == if(expected == :http, do: nil, else: expected)
      end
    end
  end

  describe "as Pea.API.LocalMessages.http_error/3 uses it" do
    test "every probed body produces an error carrying the type, code and status" do
      for {body, expected, status} <- @probed do
        %{"error" => %{"type" => raw}} = JSON.decode!(body)
        error = LocalMessages.http_error(status, [], body)

        assert error.type == expected
        assert error.status == status
        assert error.provider_code == raw
        assert error.detail.body_bytes == byte_size(body)
      end
    end

    test "the message comes from the body, not from a template" do
      [{body, _type, status} | _rest] = @probed
      error = LocalMessages.http_error(status, [], body)

      assert error.message == "Invalid API Key"
    end

    test "the body's own `code` field is ignored in favour of the response status" do
      # llama.cpp puts the status in the body as an integer. Trusting it is how a 200
      # carrying an error body gets reported as an HTTP failure, so the response line
      # wins — here they are deliberately made to disagree.
      body = ~s({"error":{"message":"nope","type":"server_error","code":500}})
      error = LocalMessages.http_error(418, [], body)

      assert error.status == 418
    end

    test "a body that is not JSON falls back to the status" do
      error = LocalMessages.http_error(401, [], "<html>gateway</html>")

      assert error.type == :http
      assert error.provider_code == nil
      assert error.message == "local_messages returned HTTP 401"
    end

    test "the committed 401 fixture maps the same way as the inline one" do
      body = File.read!("test/fixtures/llama_cpp_error_401_invalid_key.json")
      error = LocalMessages.http_error(401, [], body)

      assert error.type == :http
      assert error.provider_code == "authentication_error"
      assert error.message == "Invalid API Key"
    end

    test "the fixture contains no key, only the rejection" do
      # The probe used a throwaway localhost key. This is the assertion that keeps a
      # future recapture from committing a real one.
      body = File.read!("test/fixtures/llama_cpp_error_401_invalid_key.json")

      refute body =~ "secret"
      refute body =~ "sk-"
    end
  end
end
