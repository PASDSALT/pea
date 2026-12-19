defmodule Pea.API.HTTP do
  @moduledoc """
  HTTP connection pool and streaming helper for provider requests.

  Pea's application supervisor starts one `Finch` pool under this module's name.

  ## Defaults

      [
        protocols: [:http1],
        size: 50,
        count: 1,
        conn_max_idle_time: 30_000,
        start_pool_metrics?: true
      ]

  ## Configuration

  `config :pea, http_pools:` merges over the defaults, per key. Per-request
  timeouts come from `Pea.Config.http_opts/1`.

      config :pea, http_pools: %{default: [size: 200]}

  ## Streaming

  `stream/4` sends a built request through the pool and maps a transport failure to
  a `Pea.Error`.

      request = provider.request(context, model, credentials)
      Pea.API.HTTP.stream(request, model.opts, acc, fun)
  """

  alias Pea.{Config, Error}
  alias Pea.API.Provider

  @typedoc """
  One piece of a response, in arrival order.

      {:status, 200}
      {:headers, [{"content-type", "text/event-stream"}]}
      {:data, "event: message_start\ndata: {...}\n\n"}   # zero or more
  """
  @type chunk ::
          {:status, non_neg_integer()}
          | {:headers, [{String.t(), String.t()}]}
          | {:data, binary()}

  @default_pool [
    protocols: [:http1],
    size: 50,
    count: 1,
    conn_max_idle_time: 30_000,
    start_pool_metrics?: true
  ]

  @doc """
  Returns Finch's `:pools` map.

  `configured` defaults to `Pea.Config.http_pools/0`. Each key merges over the
  defaults. `:default` is always present.

  ## Examples

      iex> Pea.API.HTTP.pools(%{default: [size: 200]})[:default][:size]
      200

      iex> Pea.API.HTTP.pools(%{default: [size: 200]})[:default][:count]
      1
  """
  @spec pools(map()) :: map()
  def pools(configured \\ Config.http_pools()) do
    configured
    |> Map.put_new(:default, [])
    |> Map.new(fn {key, opts} -> {key, Keyword.merge(@default_pool, opts)} end)
  end

  @doc """
  Builds the pool's child spec. The argument is ignored.
  """
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts) do
    Finch.child_spec(name: __MODULE__, pools: pools())
  end

  @doc """
  Sends `request` as an HTTP `POST` through the pool and invokes `fun` for each
  `t:chunk/0`.

  `http_opts` are passed to `Pea.Config.http_opts/1`. Returns
  `{:error, %Pea.Error{type: :timeout | :transport}, acc}` on connection or
  timeout failures.
  """
  @spec stream(
          Provider.request(),
          keyword(),
          acc,
          (chunk(), acc -> {:cont, acc} | {:halt, acc})
        ) :: {:ok, acc} | {:error, Error.t(), acc}
        when acc: term()
  def stream(%{url: url, headers: headers, body: body}, http_opts, acc, fun)
      when is_function(fun, 2) do
    request = Finch.build(:post, url, headers, body)

    case Finch.stream_while(request, __MODULE__, acc, fun, Config.http_opts(http_opts)) do
      {:ok, acc} -> {:ok, acc}
      {:error, reason, acc} -> {:error, transport_error(reason, request), acc}
    end
  end

  defp transport_error(%{reason: reason}, _request) when reason in [:timeout, :request_timeout] do
    Error.new(:timeout,
      message: "no response chunk within the receive timeout",
      detail: %{reason: reason}
    )
  end

  defp transport_error(%{reason: reason} = error, request) do
    message =
      case reason do
        :econnrefused -> "connection refused at #{request.host}:#{request.port}"
        _other -> Exception.message(error)
      end

    Error.new(:transport,
      message: message,
      detail: %{reason: reason, host: request.host, port: request.port}
    )
  end
end
