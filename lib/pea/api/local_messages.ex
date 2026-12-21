defmodule Pea.API.LocalMessages do
  @moduledoc """
  Streams Anthropic Messages from [Splash](https://github.com/incoai/splash)
  or another local server that supports SSE on `POST /v1/messages`.

      model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
      context = Pea.API.Context.new(messages: [Pea.Message.user("What is a fold?")])
      {:ok, message} = Pea.API.collect(context, model)

  Use the model ID your server serves. The default origin is
  `http://127.0.0.1:8000`. Set `:base_url` on the model or in
  `config :pea, Pea.API.LocalMessages` to change it. Pea appends
  `/v1/messages`. For example, with llama.cpp on port 8080:

      Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", base_url: "http://127.0.0.1:8080")

  Authentication is optional. See `Pea.API.LocalMessages.Credentials` for
  bearer tokens. Tool calls, images and thinking depend on the server and model.

  Mix tasks accept `--provider local_messages`. Session logs record
  `"local_messages"` as the provider. Existing `Pea.API.LlamaCpp` callers
  keep their original configuration and log identifier.
  """

  use Pea.API.Messages,
    name: "local_messages",
    base_url: "http://127.0.0.1:8000"

  @doc false
  @spec headers(__MODULE__.Credentials.t() | nil, keyword()) :: [{String.t(), String.t()}]
  def headers(credentials, opts) do
    [{"anthropic-version", "2023-06-01"} | super(credentials, opts)]
  end
end
