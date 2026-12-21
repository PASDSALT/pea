defmodule Pea.API.LocalMessages do
  @moduledoc """
  Implements `Pea.API.Provider` for local servers that stream the Anthropic
  Messages API over `POST /v1/messages`, such as
  [Splash](https://github.com/incoai/splash) or `llama-server`.

      model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
      context = Pea.API.Context.new(messages: [Pea.Message.user("What is a fold?")])
      {:ok, message} = Pea.API.collect(context, model)

  Pass the exact model ID your server exposes. To target a server on another
  origin—such as `llama-server` on port `8080`—pass `:base_url` (Pea appends
  `/v1/messages`):

      Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", base_url: "http://127.0.0.1:8080")

  Support for tool calls, images, and thinking depends on the server and model.

  ## Defaults

  Built with `use Pea.API.Messages`:

    * `:name` - `"local_messages"` (recorded in session logs and accepted by
      Mix tasks as `--provider local_messages`).
    * `:base_url` - `"http://127.0.0.1:8000"`. Overridden by
      `model.opts[:base_url]` or `config :pea, Pea.API.LocalMessages, base_url: ...`.
    * `:credentials` - `Pea.API.LocalMessages.Credentials`. Optional; omits the
      `authorization` header when unconfigured.
    * `:errors` - `Pea.API.LocalMessages.Errors`.
    * Headers - sends `anthropic-version: 2023-06-01` along with any optional
      bearer token.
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
