defmodule Pea.Retry do
  @moduledoc """
  Exponential-backoff retry policy for failed model calls.

  See [How to configure retries](how-to-configure-retries.md).

  ## Options

    * `:max_retries` - maximum number of retry attempts, a non-negative integer.
      Defaults to `12`.
    * `:base_ms` - base delay for the first retry in milliseconds, a positive
      integer. Defaults to `1_000`.
    * `:max_ms` - maximum delay before jitter in milliseconds, a positive
      integer. Defaults to `60_000`.
    * `:jitter` - maximum random jitter added on top of the delay as a fraction
      of the delay, a number in `0..1`. Defaults to `0.25`.
    * `:retryable?` - a 1-arity function taking a `t:Pea.Error.t/0` and
      returning a boolean. Defaults to `&Pea.Retry.retryable?/1`.
  """

  alias Pea.Error

  @known [:max_retries, :base_ms, :max_ms, :jitter, :retryable?]

  defstruct max_retries: 12,
            base_ms: 1_000,
            max_ms: 60_000,
            jitter: 0.25,
            retryable?: &__MODULE__.retryable?/1

  @typedoc "A retry policy."
  @type t :: %__MODULE__{
          max_retries: non_neg_integer(),
          base_ms: pos_integer(),
          max_ms: pos_integer(),
          jitter: number(),
          retryable?: (Error.t() -> boolean())
        }

  @types [:transport, :timeout, :crash, :truncated, :rate_limited, :overloaded, :server_error]

  @doc """
  Builds a `Pea.Retry` struct from keyword `opts`, or returns an existing
  `Pea.Retry` struct unchanged.

  See [Options](#module-options) for supported keys. Raises `ArgumentError` for
  an unknown key, an invalid option value, or a non-list, non-struct argument.

  ## Examples

      iex> Pea.Retry.new([])
      %Pea.Retry{max_retries: 12, base_ms: 1_000, max_ms: 60_000, jitter: 0.25}

      iex> Pea.Retry.new(max_retries: 0).max_retries
      0

      iex> Pea.Retry.new(Pea.Retry.new(max_retries: 1)).max_retries
      1
  """
  @spec new(keyword() | t()) :: t()
  def new(%__MODULE__{} = policy), do: policy
  def new(opts) when is_list(opts), do: Enum.reduce(opts, %__MODULE__{}, &put/2)

  def new(other) do
    raise ArgumentError,
          "a retry policy is a Pea.Retry struct or its options as a keyword list, " <>
            "got: #{inspect(other)}"
  end

  defp put({:max_retries, n}, policy) when is_integer(n) and n >= 0,
    do: %{policy | max_retries: n}

  defp put({:base_ms, n}, policy) when is_integer(n) and n > 0, do: %{policy | base_ms: n}
  defp put({:max_ms, n}, policy) when is_integer(n) and n > 0, do: %{policy | max_ms: n}

  defp put({:jitter, j}, policy) when is_number(j) and j >= 0 and j <= 1,
    do: %{policy | jitter: j}

  defp put({:retryable?, f}, policy) when is_function(f, 1), do: %{policy | retryable?: f}

  defp put({key, value}, _policy) when key in @known do
    raise ArgumentError, "#{inspect(value)} is not a value for #{inspect(key)}"
  end

  defp put({key, _value}, _policy) do
    raise ArgumentError, "#{inspect(key)} is not a retry option, which are #{inspect(@known)}"
  end

  @doc """
  Returns `true` if `error` is retryable under the default policy.

  Returns `true` when `error.type` is one of:

    * `:transport`, `:timeout`, `:crash`, or `:truncated`
    * `:rate_limited`, `:overloaded`, or `:server_error`

  Returns `false` for all other error types.

  ## Examples

      iex> Pea.Retry.retryable?(Pea.Error.new(:overloaded, status: 529))
      true

      iex> Pea.Retry.retryable?(Pea.Error.new(:rate_limited, provider_code: "rate_limit_error"))
      true

      iex> Pea.Retry.retryable?(Pea.Error.new(:truncated))
      true

      iex> Pea.Retry.retryable?(Pea.Error.new(:http, status: 401))
      false

      iex> Pea.Retry.retryable?(Pea.Error.new(:context_overflow, status: 400))
      false
  """
  @spec retryable?(Error.t()) :: boolean()
  def retryable?(%Error{type: type}), do: type in @types

  @doc """
  Returns the base delay before `attempt` (1-indexed), in milliseconds, without
  jitter.

  When `error.detail` contains a non-negative integer `:retry_after_ms`, returns
  `min(retry_after_ms, policy.max_ms)`. Otherwise returns
  `min(policy.max_ms, policy.base_ms * 2^(attempt - 1))`.

  ## Examples

      iex> policy = Pea.Retry.new(base_ms: 1_000, max_ms: 5_000)
      iex> error = Pea.Error.new(:http, status: 529)
      iex> Enum.map(1..4, &Pea.Retry.delay_ms(policy, &1, error))
      [1000, 2000, 4000, 5000]

      iex> policy = Pea.Retry.new(base_ms: 1_000, max_ms: 5_000)
      iex> error = Pea.Error.new(:http, status: 429, detail: %{retry_after_ms: 3_000})
      iex> Pea.Retry.delay_ms(policy, 1, error)
      3000
  """
  @spec delay_ms(t(), pos_integer(), Error.t()) :: non_neg_integer()
  def delay_ms(%__MODULE__{max_ms: max}, _attempt, %Error{detail: %{retry_after_ms: ms}})
      when is_integer(ms) and ms >= 0 do
    min(ms, max)
  end

  def delay_ms(%__MODULE__{base_ms: base, max_ms: max}, attempt, %Error{})
      when is_integer(attempt) and attempt > 0 do
    min(max, base * Integer.pow(2, attempt - 1))
  end

  @doc """
  Returns the maximum jitter in milliseconds (`round(delay_ms * policy.jitter)`)
  for `delay_ms`.

  ## Examples

      iex> Pea.Retry.jitter_span(Pea.Retry.new(jitter: 0.25), 1_000)
      250

      iex> Pea.Retry.jitter_span(Pea.Retry.new(jitter: 0), 1_000)
      0
  """
  @spec jitter_span(t(), non_neg_integer()) :: non_neg_integer()
  def jitter_span(%__MODULE__{jitter: jitter}, delay_ms), do: round(delay_ms * jitter)

  @doc """
  Returns whether to retry a failed call, and the wait before it.

  `attempt` is the failure number (`1` for the first failure). Returns
  `{:retry, wait_ms}` while `attempt <= policy.max_retries`, `error.type` is not
  `:context_overflow`, and `policy.retryable?.(error)` returns `true`. `wait_ms`
  is `delay_ms/3` plus a uniform random jitter in `0..jitter_span/2`. Returns
  `:give_up` otherwise.

  ## Examples

      iex> policy = Pea.Retry.new(max_retries: 2, base_ms: 1_000, jitter: 0)
      iex> error = Pea.Error.new(:overloaded, status: 529)
      iex> Enum.map(1..3, &Pea.Retry.next(policy, &1, error))
      [{:retry, 1000}, {:retry, 2000}, :give_up]

      iex> policy = Pea.Retry.new(retryable?: fn _error -> true end)
      iex> Pea.Retry.next(policy, 1, Pea.Error.new(:context_overflow, status: 400))
      :give_up
  """
  @spec next(t(), pos_integer(), Error.t()) :: {:retry, non_neg_integer()} | :give_up
  def next(%__MODULE__{} = policy, attempt, %Error{} = error)
      when is_integer(attempt) and attempt > 0 do
    if attempt <= policy.max_retries and error.type != :context_overflow and
         policy.retryable?.(error) do
      delay_ms = delay_ms(policy, attempt, error)

      {:retry, delay_ms + jitter(policy, delay_ms)}
    else
      :give_up
    end
  end

  # Added, never subtracted: a retry-after is a floor the provider set.
  defp jitter(policy, delay_ms) do
    case jitter_span(policy, delay_ms) do
      0 -> 0
      span -> :rand.uniform(span + 1) - 1
    end
  end
end
