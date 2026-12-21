defmodule Pea.API.LlamaCpp do
  @moduledoc """
  For new integrations see `Pea.API.LocalMessages`. This provider preserves
  the `llama_cpp` identifier, configuration and port for existing callers.

  Implements `Pea.API.Provider` for a local `llama-server` over its
  `/v1/messages` endpoint.

  ```sh
  llama-server --models-dir ~/models --jinja --port 8080
  ```

  ```elixir
  model = Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b")
  context = Pea.API.Context.new(messages: [Pea.Message.user("What is a fold?")])
  {:ok, message} = Pea.API.collect(context, model)
  ```

  ## Defaults

  Built with `use Pea.API.Messages`:

    * `:name` - `"llama_cpp"`.
    * `:base_url` - `"http://127.0.0.1:8080"`. Overridden by
      `model.opts[:base_url]` or `config :pea, Pea.API.LlamaCpp, base_url: ...`.
    * `:credentials` - `Pea.API.LlamaCpp.Credentials`. Optional; omits the
      `authorization` header when unconfigured.
    * `:errors` - `Pea.API.LlamaCpp.Errors`.
  """

  use Pea.API.Messages,
    name: "llama_cpp",
    base_url: "http://127.0.0.1:8080"
end
