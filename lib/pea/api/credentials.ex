defmodule Pea.API.Credentials do
  @moduledoc """
  Behaviour and helpers for resolving provider credentials from config and
  building `authorization` headers.

      defmodule Pea.API.Acme.Credentials do
        @behaviour Pea.API.Credentials

        @derive {Inspect, only: []}   # inspect/1 renders no field
        @enforce_keys [:token]
        defstruct [:token]

        @type t :: %__MODULE__{token: String.t()}

        @impl true
        @spec resolve() :: {:ok, t()} | {:error, Pea.Error.t()}
        def resolve, do: Pea.API.Credentials.resolve(Pea.API.Acme, true)
      end

      # config/runtime.exs
      config :pea, Pea.API.Acme,
        credentials: %Pea.API.Acme.Credentials{token: System.fetch_env!("ACME_API_KEY")}

  `Pea.API.LocalMessages.Credentials` is the shipped example.
  See [How to set up credentials](how-to-set-up-credentials.md).
  """

  alias Pea.Error

  @doc """
  Returns the provider's credentials struct from config.

  Returns `{:ok, nil}` when none is set and the provider needs none.
  """
  @callback resolve() :: {:ok, struct() | nil} | {:error, Error.t()}

  @doc """
  Reads `:credentials` for `provider` via `Pea.Config.provider/3`.

  Returns `{:ok, credentials}` when a value is configured. When nothing is
  configured, returns `{:error, missing_error(provider)}` if `required?` is
  `true`, or `{:ok, nil}` if `required?` is `false`.

  ## Examples

      iex> Pea.API.Credentials.resolve(Pea.API.LocalMessages, false)
      {:ok, nil}

      iex> {:error, error} = Pea.API.Credentials.resolve(Pea.API.LocalMessages, true)
      iex> {error.type, error.detail}
      {:missing_credentials, %{provider: Pea.API.LocalMessages}}
  """
  @spec resolve(module(), boolean()) :: {:ok, term()} | {:error, Error.t()}
  def resolve(provider, required?) when is_atom(provider) and is_boolean(required?) do
    case Pea.Config.provider(provider, :credentials) do
      nil when required? -> {:error, missing_error(provider)}
      credentials -> {:ok, credentials}
    end
  end

  @doc """
  Builds the `:missing_credentials` error for a provider with no credentials set.

  ## Examples

      iex> error = Pea.API.Credentials.missing_error(Pea.API.LocalMessages)
      iex> {error.type, error.detail}
      {:missing_credentials, %{provider: Pea.API.LocalMessages}}
  """
  @spec missing_error(module()) :: Error.t()
  def missing_error(provider) when is_atom(provider) do
    Error.new(:missing_credentials,
      message:
        "no credentials for #{inspect(provider)}. Put a credentials struct on the" <>
          " model as :credentials, or set config :pea, #{inspect(provider)}," <>
          " credentials: to one.",
      detail: %{provider: provider}
    )
  end

  @doc """
  Returns the `authorization: Bearer` header for a token, or `[]` for `nil`.

  ## Examples

      iex> Pea.API.Credentials.bearer(%Pea.API.LocalMessages.Credentials{token: "k1"})
      [{"authorization", "Bearer k1"}]

      iex> Pea.API.Credentials.bearer(%Pea.API.LocalMessages.Credentials{token: nil})
      []

      iex> Pea.API.Credentials.bearer(nil)
      []
  """
  @spec bearer(%{:token => String.t() | nil, optional(atom()) => term()} | nil) ::
          [{String.t(), String.t()}]
  def bearer(nil), do: []
  def bearer(%{token: nil}), do: []
  def bearer(%{token: token}) when is_binary(token), do: [{"authorization", "Bearer #{token}"}]
end
