defmodule Pea.API.Messages do
  @moduledoc """
  Implements `Pea.API.Provider` for services that speak the `/v1/messages` SSE
  protocol.

      defmodule Pea.API.Acme do
        use Pea.API.Messages,
          name: "acme",
          base_url: "https://api.acme.example",
          request_id_header: "x-acme-request-id"
      end

  `use Pea.API.Messages` defines the `Pea.API.Provider` callbacks using
  `Pea.API.Messages.Body`, `Pea.API.SSE.Decoder`, and
  `Pea.API.Messages.Translator`, plus two overridable helpers:

    * `headers(credentials, opts)` - defaults to `Pea.API.Credentials.bearer/1`.
    * `url(model)` - resolves the base URL from `model.opts[:base_url]`,
      `Pea.Config.provider/2`, or `:base_url`, and appends `"/v1/messages"`.

  Every `Pea.API.Provider` callback, `headers/2`, and `url/1` are
  `defoverridable`. See [How to implement a new provider](how-to-implement-a-new-provider.md).

  ## Options

    * `:name` - required. The provider's string identifier, returned by
      `c:Pea.API.Provider.name/0`.
    * `:base_url` - required. Default base URL before `/v1/messages`.
    * `:credentials` - module implementing `Pea.API.Credentials`. Defaults to
      `__MODULE__.Credentials`.
    * `:errors` - module implementing `Pea.API.Errors`. Defaults to
      `__MODULE__.Errors`.
    * `:request_id_header` - response header name read by
      `c:Pea.API.Provider.request_id/2`. Overridden by
      `model.opts[:request_id_header]` or `Pea.Config.provider/2`. Defaults to
      `nil`.
  """

  alias Pea.{Error, Model}
  alias Pea.API.Context
  alias Pea.API.Messages.{Body, Translator}
  alias Pea.API.SSE.Decoder

  @base_headers [
    {"content-type", "application/json"},
    {"accept", "text/event-stream"}
  ]

  @doc false
  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    base_url = Keyword.fetch!(opts, :base_url)
    credentials = Keyword.get(opts, :credentials, quote(do: __MODULE__.Credentials))
    errors = Keyword.get(opts, :errors, quote(do: __MODULE__.Errors))
    request_id_header = Keyword.get(opts, :request_id_header)

    quote do
      @behaviour Pea.API.Provider

      @impl Pea.API.Provider
      def name, do: unquote(name)

      @impl Pea.API.Provider
      def credentials(%Pea.Model{opts: opts}) do
        case opts[:credentials] do
          nil -> unquote(credentials).resolve()
          %unquote(credentials){} = given -> {:ok, given}
          other -> {:error, Pea.Error.wrong_credentials(unquote(credentials), other)}
        end
      end

      @impl Pea.API.Provider
      def request(%Pea.API.Context{} = context, %Pea.Model{opts: opts} = model, credentials) do
        headers = headers(credentials, opts)
        unquote(__MODULE__).request(context, model, url(model), headers)
      end

      @impl Pea.API.Provider
      def decoder(%Pea.Model{}), do: {unquote(Decoder), unquote(Decoder).new()}

      @impl Pea.API.Provider
      def translator(%Pea.Model{} = model) do
        {unquote(Translator), unquote(Translator).new(model, errors: unquote(errors))}
      end

      @impl Pea.API.Provider
      def request_id(%Pea.Model{opts: opts}, headers) do
        name =
          opts[:request_id_header] ||
            Pea.Config.provider(__MODULE__, :request_id_header) ||
            unquote(request_id_header)

        unquote(__MODULE__).request_id(headers, name)
      end

      @impl Pea.API.Provider
      def http_error(status, headers, body) do
        unquote(__MODULE__).http_error(status, body,
          errors: unquote(errors),
          service: unquote(name),
          headers: headers
        )
      end

      @doc false
      def headers(credentials, _opts), do: Pea.API.Credentials.bearer(credentials)

      @doc false
      def url(%Pea.Model{} = model) do
        base = Pea.Config.provider(__MODULE__, :base_url) || unquote(base_url)
        unquote(__MODULE__).url(model, base)
      end

      defoverridable Pea.API.Provider
      defoverridable headers: 2, url: 1
    end
  end

  @doc """
  Reads the value of header `name` from `headers`, or `nil`.

  Header names compare case-insensitively. A `nil` name returns `nil`.

  ## Examples

      iex> Pea.API.Messages.request_id([{"Request-Id", "req-1"}], "request-id")
      "req-1"

      iex> Pea.API.Messages.request_id([{"content-type", "text/event-stream"}], "request-id")
      nil

      iex> Pea.API.Messages.request_id([{"request-id", "req-1"}], nil)
      nil
  """
  @spec request_id([{String.t(), String.t()}], String.t() | nil) :: String.t() | nil
  def request_id(headers, nil) when is_list(headers), do: nil

  def request_id(headers, name) when is_list(headers) and is_binary(name) do
    header(headers, name)
  end

  defp header(headers, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {key, value} -> if String.downcase(key) == name, do: value end)
  end

  @doc """
  Builds the `/v1/messages` URL from the model's `:base_url`, or `default_base`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3")
      iex> Pea.API.Messages.url(model, "http://127.0.0.1:8000/")
      "http://127.0.0.1:8000/v1/messages"

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3", base_url: "http://127.0.0.1:8081")
      iex> Pea.API.Messages.url(model, "http://127.0.0.1:8000")
      "http://127.0.0.1:8081/v1/messages"
  """
  @spec url(Model.t(), String.t()) :: String.t()
  def url(%Model{opts: opts}, default_base) when is_binary(default_base) do
    base = opts[:base_url] || default_base
    "#{String.trim_trailing(base, "/")}/v1/messages"
  end

  @doc """
  Builds a Messages request to `url`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3")
      iex> context = Pea.API.Context.new(messages: [Pea.Message.user("hi")])
      iex> request = Pea.API.Messages.request(context, model,
      ...>   "http://127.0.0.1:8000/v1/messages", [{"authorization", "Bearer k1"}])
      iex> request.headers
      [
        {"content-type", "application/json"},
        {"accept", "text/event-stream"},
        {"authorization", "Bearer k1"}
      ]
      iex> JSON.decode!(request.body)["model"]
      "qwen3"
  """
  @spec request(Context.t(), Model.t(), String.t(), [{String.t(), String.t()}]) ::
          Pea.API.Provider.request()
  def request(%Context{} = context, %Model{} = model, url, headers)
      when is_binary(url) and is_list(headers) do
    body = context |> Body.build_body(model) |> JSON.encode!()
    %{url: url, headers: @base_headers ++ headers, body: body}
  end

  @doc """
  Builds a `Pea.Error` for a non-200 response.

  Decodes `body` as `{"error" => %{"type" => code, "message" => message}}` when
  possible. Resolves `error.type` via `errors.parse(code)`, falling back to
  `Pea.API.Errors.from_status/1` and then `:http`. A non-negative integer
  `retry-after` header (in seconds) is recorded as `detail.retry_after_ms`.

  ## Options

    * `:errors` - required. The `Pea.API.Errors` module for this service.
    * `:service` - required. Named in the fallback message when the body has no
      `"message"`.
    * `:headers` - the response headers. Defaults to `[]`.

  ## Examples

      iex> body = ~s({"error":{"type":"not_found_error","message":"model not found"}})
      iex> error = Pea.API.Messages.http_error(404, body,
      ...>   errors: Pea.API.LocalMessages.Errors, service: "local_messages")
      iex> {error.type, error.status, error.provider_code, error.message}
      {:http, 404, "not_found_error", "model not found"}

      iex> body = ~s({"error":{"type":"exceed_context_size_error","message":"too long"}})
      iex> error = Pea.API.Messages.http_error(400, body,
      ...>   errors: Pea.API.LocalMessages.Errors, service: "local_messages")
      iex> {error.type, error.provider_code}
      {:context_overflow, "exceed_context_size_error"}

      iex> error = Pea.API.Messages.http_error(503, "<html>",
      ...>   errors: Pea.API.LocalMessages.Errors, service: "local_messages")
      iex> {error.type, error.provider_code, error.message}
      {:overloaded, nil, "local_messages returned HTTP 503"}

      iex> error = Pea.API.Messages.http_error(429, "",
      ...>   errors: Pea.API.LocalMessages.Errors, service: "local_messages",
      ...>   headers: [{"retry-after", "7"}])
      iex> error.detail
      %{body_bytes: 0, retry_after_ms: 7000}
  """
  @spec http_error(non_neg_integer(), binary(), keyword()) :: Error.t()
  def http_error(status, body, opts) do
    errors = Keyword.fetch!(opts, :errors)
    service = Keyword.fetch!(opts, :service)
    headers = Keyword.get(opts, :headers, [])
    error = decoded_error(body)
    type = errors.parse(error["type"]) || Pea.API.Errors.from_status(status) || :http

    Error.new(type,
      status: status,
      provider_code: error["type"],
      message: error["message"] || "#{service} returned HTTP #{status}",
      detail: detail(body, headers)
    )
  end

  defp detail(body, headers) do
    detail = %{body_bytes: byte_size(body)}

    case retry_after_ms(headers) do
      nil -> detail
      ms -> Map.put(detail, :retry_after_ms, ms)
    end
  end

  defp retry_after_ms(headers) do
    with value when is_binary(value) <- header(headers, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      seconds * 1_000
    else
      _other -> nil
    end
  end

  defp decoded_error(body) do
    case JSON.decode(body) do
      {:ok, %{"error" => %{} = error}} -> error
      _other -> %{}
    end
  end
end
