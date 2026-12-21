defmodule Pea.API.LocalMessagesTest do
  use ExUnit.Case, async: true

  alias Pea.API.{Context, LocalMessages}
  alias Pea.Model

  use Pea.API.Provider.ConformanceTest,
    provider: Pea.API.LocalMessages,
    captures: [
      "test/fixtures/llama_cpp_messages_haiku.sse",
      "test/fixtures/llama_cpp_messages_haiku_tools.sse",
      "test/fixtures/llama_cpp_messages_haiku_thinking.sse"
    ],
    errors: Pea.API.LocalMessages.Errors,
    credentials_required: false

  doctest Pea.API.LocalMessages.Credentials
  doctest Pea.API.LocalMessages.Errors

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

  defp context, do: Context.new(messages: [Pea.Message.user("hi")])
end
