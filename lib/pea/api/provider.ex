defmodule Pea.API.Provider do
  @moduledoc """
  Behaviour for LLM API providers.

  A `t:Pea.Model.t/0` names its provider module. `Pea.API.stream/2` reads that
  module off the model and calls these callbacks.

  Response streaming delegates to two behaviours: `Pea.API.Decoder` frames
  socket chunks into protocol events, and `Pea.API.Translator` turns those into
  `t:Pea.API.Event.t/0` values.

      socket bytes ──Pea.API.Decoder──▶ protocol events ──Pea.API.Translator──▶ [Pea.API.Event]

  ## `/v1/messages` providers

  Providers that speak the `/v1/messages` SSE wire format can
  `use Pea.API.Messages` instead of implementing these callbacks directly:

      defmodule Pea.API.Acme do
        use Pea.API.Messages,
          name: "acme",
          base_url: "https://api.acme.example",
          request_id_header: "x-acme-request-id"
      end

  See [How to implement a new provider](how-to-implement-a-new-provider.md).
  """

  alias Pea.{Error, Model}
  alias Pea.API.{Context, Decoder, Translator}

  @typedoc """
  Whatever `c:credentials/1` returned. Passed to `c:request/3`.
  """
  @type credentials :: term()

  @typedoc """
  One HTTP request, ready to send.

      %{
        url: "http://127.0.0.1:8000/v1/messages",
        headers: [{"content-type", "application/json"}, {"accept", "text/event-stream"}],
        body: ~s({"model":"qwen3-8b","stream":true,...})
      }
  """
  @type request :: %{
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary()
        }

  @doc "Returns the provider identifier string."
  @callback name() :: String.t()

  @doc "Resolves credentials from the model's `opts` and config."
  @callback credentials(Model.t()) :: {:ok, credentials()} | {:error, Error.t()}

  @doc """
  Builds the request for one generation.

      credentials = %Pea.API.LocalMessages.Credentials{token: nil}
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      context = Pea.API.Context.new(messages: [Pea.Message.user("hi")])

      %{url: "http://127.0.0.1:8000/v1/messages", headers: _headers, body: _body} =
        Pea.API.LocalMessages.request(context, model, credentials)
  """
  @callback request(Context.t(), Model.t(), credentials()) :: request()

  @doc """
  Returns the framing decoder for the response.

  `module` is a module that implements `Pea.API.Decoder`.
  """
  @callback decoder(Model.t()) :: {module(), Decoder.state()}

  @doc """
  Returns the translator for the response.

  `module` is a module that implements `Pea.API.Translator`.
  """
  @callback translator(Model.t()) :: {module(), Translator.state()}

  @doc "Returns the request id from the response headers, or `nil`."
  @callback request_id(Model.t(), [{String.t(), String.t()}]) :: String.t() | nil

  @doc "Builds the `Pea.Error` for a non-200 response."
  @callback http_error(
              status :: non_neg_integer(),
              headers :: [{String.t(), String.t()}],
              body :: binary()
            ) :: Error.t()
end
