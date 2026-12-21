defmodule Pea.Error do
  @moduledoc """
  Structured errors returned by `Pea.API` and `Pea.Compactor`, and carried on
  `Pea.Message.Assistant` and `Pea.Session.Entry.Error`.

      context = Pea.API.Context.new(messages: [Pea.Message.user("hi")])
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")

      case Pea.API.collect(context, model) do
        {:ok, message} -> message
        {:error, %Pea.Error{type: :rate_limited}} -> :retry_later
        {:error, %Pea.Error{type: :context_overflow}} -> :compact
        {:error, %Pea.Error{message: message}} -> Logger.error(message)
      end
  """

  @typedoc """
  The category of a `Pea.Error`.

    * `:missing_credentials` - credentials were missing or had the wrong struct
      type before any request was sent.
    * `:http` - a non-200 HTTP response with no mapped `t:provider_type/0`.
    * `:stream_exception` - a mid-stream error event after HTTP 200 with no
      mapped `t:provider_type/0`.
    * `:protocol` - the response framing or payload did not decode.
    * `:truncated` - the stream ended before the provider's last event.
    * `:transport` - the network connection failed.
    * `:timeout` - a wait for the response ran out, or the provider timed out.
    * `:aborted` - the caller cancelled the stream.
    * `:crash` - the request process exited abnormally.
    * `:compactor` - a compaction strategy failed or returned an invalid result.
    * `:context_overflow` - the request and output exceeded the model's context
      window.
    * `:rate_limited` - the provider rejected the request due to rate limits.
    * `:overloaded` - the provider is overloaded or temporarily unavailable.
    * `:server_error` - the provider failed with an internal server error.
  """
  @type type ::
          :missing_credentials
          | :http
          | :stream_exception
          | :protocol
          | :truncated
          | :transport
          | :timeout
          | :aborted
          | :crash
          | :compactor
          | provider_type()

  @typedoc """
  Error types that a `Pea.API.Errors` module maps provider error codes to.

  `:context_overflow` triggers reactive compaction when a compactor is
  configured; `Pea.Retry.retryable?/1` treats the remaining types as retryable.
  """
  @type provider_type ::
          :context_overflow | :rate_limited | :overloaded | :server_error | :timeout

  @typedoc "The unmapped error code or type string received from the provider."
  @type provider_code :: String.t()

  @enforce_keys [:type]
  defstruct [
    :type,
    :status,
    :provider_code,
    :message,
    :request_id,
    :detail,
    :partial
  ]

  @typedoc """
  A structured error.

    * `:type` - error category, a `t:type/0`.
    * `:status` - HTTP status code, when the error came from an HTTP response.
    * `:provider_code` - unmapped provider error code, a `t:provider_code/0`.
    * `:message` - human-readable error message.
    * `:request_id` - provider request identifier string.
    * `:detail` - additional structured context for the error.
    * `:partial` - any partial `t:Pea.Message.Assistant.t/0` assembled before
      the stream failed.
  """
  @type t :: %__MODULE__{
          type: type(),
          status: pos_integer() | nil,
          provider_code: provider_code() | nil,
          message: String.t() | nil,
          request_id: String.t() | nil,
          detail: term(),
          partial: Pea.Message.Assistant.t() | nil
        }

  @doc """
  Builds a `Pea.Error` struct of the given `type`.

  ## Options

    * `:status` - HTTP status code, a positive integer. Defaults to `nil`.
    * `:provider_code` - unmapped provider error string. Defaults to `nil`.
    * `:message` - human-readable description. Defaults to `nil`.
    * `:request_id` - provider request identifier string. Defaults to `nil`.
    * `:detail` - arbitrary structured term. Defaults to `nil`.
    * `:partial` - partial `t:Pea.Message.Assistant.t/0`. Defaults to `nil`.

  ## Examples

      iex> Pea.Error.new(:aborted, message: "cancelled by caller")
      %Pea.Error{type: :aborted, message: "cancelled by caller"}
  """
  @spec new(type(), keyword()) :: t()
  def new(type, opts \\ []) do
    struct!(%__MODULE__{type: type}, opts)
  end

  @doc """
  Builds a `:missing_credentials` error when a `:credentials` option is not a
  struct of module `expected`.

  ## Examples

      iex> error = Pea.Error.wrong_credentials(Pea.API.LocalMessages.Credentials, %{token: "sk-1"})
      iex> {error.type, error.detail}
      {:missing_credentials, %{expected: Pea.API.LocalMessages.Credentials, got: nil}}

      iex> error =
      ...>   Pea.Error.wrong_credentials(
      ...>     Pea.API.LocalMessages.Credentials,
      ...>     %Pea.Model{id: "qwen3-8b", provider: Pea.API.LocalMessages}
      ...>   )
      iex> error.detail.got
      Pea.Model
  """
  @spec wrong_credentials(module(), term()) :: t()
  def wrong_credentials(expected, got) when is_atom(expected) do
    got = struct_module(got)

    new(:missing_credentials,
      message:
        "the :credentials option holds #{describe(got)}, not a #{inspect(expected)}." <>
          " Each provider resolves its own credentials struct; pass the one" <>
          " belonging to the model's provider.",
      detail: %{expected: expected, got: got}
    )
  end

  defp struct_module(%module{}), do: module
  defp struct_module(_other), do: nil

  defp describe(nil), do: "something that is not a credentials struct"
  defp describe(module), do: "a #{inspect(module)}"
end
