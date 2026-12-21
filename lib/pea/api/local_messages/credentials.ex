defmodule Pea.API.LocalMessages.Credentials do
  @moduledoc """
  Resolves the optional API key for a local Messages server.

  `resolve/0` returns `{:ok, nil}` when no credentials are configured, and
  `Pea.API.Credentials.bearer/1` returns `[]` for `nil` or `token: nil`.

  The struct derives `Inspect` with no fields. Read `:token` to see the key.

      iex> credentials = %Pea.API.LocalMessages.Credentials{token: "k1"}
      iex> credentials.token
      "k1"

      iex> Pea.API.LocalMessages.Credentials.resolve()
      {:ok, nil}

  See [How to set up credentials](how-to-set-up-credentials.md).
  """

  alias Pea.API.Credentials

  @behaviour Pea.API.Credentials

  @derive {Inspect, only: []}
  @enforce_keys [:token]
  defstruct [:token]

  @typedoc "Credentials for a local Messages server."
  @type t :: %__MODULE__{token: String.t() | nil}

  @doc """
  Reads the struct from `config :pea, Pea.API.LocalMessages, credentials:`.

  `Pea.API.Credentials.resolve/2` lists the return values.
  """
  @impl Pea.API.Credentials
  @spec resolve() :: {:ok, t() | nil} | {:error, Pea.Error.t()}
  def resolve, do: Credentials.resolve(Pea.API.LocalMessages, false)
end
