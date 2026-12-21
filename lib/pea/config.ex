defmodule Pea.Config do
  @moduledoc """
  Reads `:pea` application configuration from the `Application` environment.

      config :pea,
        receive_timeout: 60_000,
        content_timeout: 300_000,
        pool_timeout: 5_000,
        http_pools: %{},
        default_storage_ttl: :timer.hours(1)

  Provider-specific keys are configured under the provider module:

      config :pea, Pea.API.LocalMessages, base_url: "http://localhost:8000"
  """

  @doc """
  Returns the `:http_pools` map for the HTTP connection pool started by Pea.

  Defaults to `%{}`. Entries set here are merged into the defaults in
  `Pea.API.HTTP.pools/1`.
  """
  @spec http_pools() :: map()
  def http_pools, do: get(:http_pools, %{})

  @doc """
  Returns `key` from a provider's application configuration, or `default` when
  unset.

  Reads from the keyword list under `config :pea, module`.

  ## Examples

      iex> Pea.Config.provider(Pea.API.LocalMessages, :base_url)
      nil

      iex> Pea.Config.provider(Pea.API.LocalMessages, :region, "us-east-1")
      "us-east-1"
  """
  @spec provider(module(), atom(), term()) :: term()
  def provider(module, key, default \\ nil) when is_atom(module) and is_atom(key) do
    :pea
    |> Application.get_env(module, [])
    |> Keyword.get(key, default)
  end

  @doc """
  Returns the maximum time to wait for the next response chunk, in milliseconds.

  Reads `:receive_timeout` from `:pea` application config. Defaults to `60_000`.
  """
  @spec receive_timeout() :: timeout()
  def receive_timeout, do: get(:receive_timeout, 60_000)

  @doc """
  Returns the maximum time a model call waits for its next event, in milliseconds.

  Reads `:content_timeout` from `:pea` application config. Defaults to `300_000`.
  Pings and other bytes that produce no event do not count. A call that times out
  ends with a `:timeout` error. `:infinity` turns the timeout off.

  ## Examples

      iex> Pea.Config.content_timeout()
      300_000
  """
  @spec content_timeout() :: timeout()
  def content_timeout, do: get(:content_timeout, 300_000)

  @doc """
  Returns the maximum time to wait for a connection from the HTTP pool, in
  milliseconds.

  Reads `:pool_timeout` from `:pea` application config. Defaults to `5_000`.
  """
  @spec pool_timeout() :: timeout()
  def pool_timeout, do: get(:pool_timeout, 5_000)

  @doc """
  Returns how long `Pea.Storage.Buffer` retains an idle session's entries, in
  milliseconds.

  Reads `:default_storage_ttl` from `:pea` application config. Defaults to
  `3_600_000` (one hour).

  ## Examples

      iex> Pea.Config.default_storage_ttl()
      3_600_000
  """
  @spec default_storage_ttl() :: pos_integer() | :infinity
  def default_storage_ttl, do: get(:default_storage_ttl, :timer.hours(1))

  @doc """
  Returns keyword HTTP timeout options, merging `opts` over the configured
  defaults.

  ## Options

    * `:receive_timeout` - chunk receive timeout in milliseconds. Defaults to
      `receive_timeout/0`.
    * `:pool_timeout` - connection checkout timeout in milliseconds. Defaults to
      `pool_timeout/0`.

  ## Examples

      iex> Pea.Config.http_opts(receive_timeout: 5_000, pool_timeout: 30_000)
      [receive_timeout: 5_000, pool_timeout: 30_000]
  """
  @spec http_opts(keyword()) :: keyword()
  def http_opts(opts \\ []) do
    [
      receive_timeout: Keyword.get_lazy(opts, :receive_timeout, &receive_timeout/0),
      pool_timeout: Keyword.get_lazy(opts, :pool_timeout, &pool_timeout/0)
    ]
  end

  defp get(key, default), do: Application.get_env(:pea, key, default)
end
