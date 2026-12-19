defmodule Pea.API.Errors do
  @moduledoc """
  Behaviour and HTTP status mapping for provider error codes.

  A provider implements `c:parse/1` to map its wire error strings into
  `t:Pea.Error.provider_type/0` atoms (`:context_overflow`, `:rate_limited`,
  `:overloaded`, `:server_error`, `:timeout`), or `nil` when unmapped.

      defmodule Pea.API.Acme.Errors do
        @behaviour Pea.API.Errors

        @codes %{
          "context_length_exceeded" => :context_overflow,
          "overloaded_error" => :overloaded,
          "rate_limit_error" => :rate_limited
        }

        @impl true
        def parse(raw), do: Map.get(@codes, raw)
      end
  """

  @doc """
  Maps an HTTP status code to a `t:Pea.Error.provider_type/0`, or `nil`.

  | status | type |
  |---|---|
  | 408, 504 | `:timeout` |
  | 429 | `:rate_limited` |
  | 500, 502 | `:server_error` |
  | 503, 529 | `:overloaded` |

  ## Examples

      iex> Pea.API.Errors.from_status(529)
      :overloaded

      iex> Pea.API.Errors.from_status(401)
      nil
  """
  @spec from_status(non_neg_integer()) :: Pea.Error.provider_type() | nil
  def from_status(status) when status in [408, 504], do: :timeout
  def from_status(429), do: :rate_limited
  def from_status(status) when status in [500, 502], do: :server_error
  def from_status(status) when status in [503, 529], do: :overloaded
  def from_status(_status), do: nil

  @doc """
  Maps a provider error code string to a `t:Pea.Error.provider_type/0`, or `nil`.

  Returns `nil` for an unmapped string or `nil`.
  """
  @callback parse(String.t() | nil) :: Pea.Error.provider_type() | nil
end
