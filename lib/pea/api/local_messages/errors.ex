defmodule Pea.API.LocalMessages.Errors do
  @moduledoc """
  Maps known local Messages error `type` strings onto `t:Pea.Error.provider_type/0`.

  Implements `Pea.API.Errors`.

      {"error": {"message": "Invalid API Key",
                 "type": "authentication_error",
                 "code": 401}}

  ## Codes returned by llama.cpp

  | `type` | status | `parse/1` | `t:Pea.Error.type/0` |
  |---|---|---|---|
  | `exceed_context_size_error` | 400 | `:context_overflow` | `:context_overflow` |
  | `server_error` | 500 | `:server_error` | `:server_error` |
  | `authentication_error` | 401 | `nil` | `:http` |
  | `not_found_error` | 404 | `nil` | `:http` |
  | `invalid_request_error` | 400 | `nil` | `:http` |
  """

  @behaviour Pea.API.Errors

  @codes %{
    "exceed_context_size_error" => :context_overflow,
    "server_error" => :server_error
  }

  @doc """
  Maps an error `type` string to a `t:Pea.Error.provider_type/0`,
  or `nil` when unmapped.

  ## Examples

      iex> Pea.API.LocalMessages.Errors.parse("exceed_context_size_error")
      :context_overflow

      iex> Pea.API.LocalMessages.Errors.parse("some_new_error")
      nil
  """
  @impl Pea.API.Errors
  @spec parse(String.t() | nil) :: Pea.Error.provider_type() | nil
  def parse(raw), do: Map.get(@codes, raw)
end
