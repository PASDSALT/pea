defmodule Pea.Compactor.Budget do
  @moduledoc """
  Compares measured token usage in a `Pea.Session.Context` against a context
  window and reserve.

  A `t:t/0` struct holds `:window`, `:reserve`, and `:tokens`. Compaction
  strategies typically build one per turn in `c:Pea.Compactor.should_compact?/3`:

  ```elixir
  def should_compact?(context, _model, opts) do
    context
    |> Pea.Compactor.Budget.for_turn(opts)
    |> Pea.Compactor.Budget.over?()
  end
  ```

  ## Measured usage

  `for_turn/2` finds the newest `Pea.Session.Entry.AssistantMessage` in
  `context.entries` whose `Pea.Usage.total/1` is greater than `0` and sets
  `:tokens` to that total. Because `Pea.Session.context/2` starts at the latest
  compaction, earlier assistant messages are already excluded.

  When no assistant message in `context.entries` has nonzero usage (such as on
  the first turn, immediately after a compaction, or when a provider does not
  report usage), `:tokens` is `0`.

  ## Window and reserve

  `:window` is the configured `:context_window` (or `nil` when unconfigured).
  `:reserve` is the token headroom kept below `:window` (default
  `div(window, 5)`, or `0` when `:window` is `nil`). `mark/1` returns the
  compaction threshold `max(window - reserve, 0)`, and `over?/1` returns `true`
  when `:tokens` exceeds `mark/1`. When `:window` is `nil`, `over?/1` is always
  `false`.
  """

  alias Pea.Session.Context
  alias Pea.Session.Entry.AssistantMessage
  alias Pea.Usage

  @enforce_keys [:window]
  defstruct [:window, reserve: 0, tokens: 0]

  @typedoc """
  Token budget for a session turn.

  `:window` is the context window in tokens (or `nil`), `:reserve` is the token
  headroom subtracted from `:window`, and `:tokens` is the measured token count.
  """
  @type t :: %__MODULE__{
          window: pos_integer() | nil,
          reserve: non_neg_integer(),
          tokens: non_neg_integer()
        }

  @doc """
  Creates a `t:t/0` struct with `tokens: 0`.

  ## Options

    * `:context_window` - positive integer context window in tokens, or `nil`.
      Defaults to `nil`. Any other value raises `FunctionClauseError`.
    * `:reserve` - non-negative integer token reserve, or `nil`. Defaults to
      `div(window, 5)` when `:context_window` is set, or `0` when
      `:context_window` is `nil`. Any other value raises `FunctionClauseError`.

  ## Examples

      iex> budget = Pea.Compactor.Budget.new(context_window: 200_000)
      iex> {budget.window, budget.reserve, budget.tokens}
      {200_000, 40_000, 0}

      iex> Pea.Compactor.Budget.new(context_window: 200_000, reserve: 16_000).reserve
      16_000

      iex> budget = Pea.Compactor.Budget.new()
      iex> {budget.window, Pea.Compactor.Budget.remaining(budget)}
      {nil, 0}
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    window = window(Keyword.get(opts, :context_window))

    %__MODULE__{window: window, reserve: reserve(Keyword.get(opts, :reserve), window)}
  end

  defp window(nil), do: nil
  defp window(window) when is_integer(window) and window > 0, do: window

  defp reserve(nil, nil), do: 0
  defp reserve(nil, window), do: div(window, 5)
  defp reserve(reserve, _window) when is_integer(reserve) and reserve >= 0, do: reserve

  @doc """
  Builds a `t:t/0` for `context` from `opts[:context_window]`, `opts[:reserve]`,
  and the newest assistant message with nonzero usage in `context.entries`.

  Other keys in `opts` are ignored.

  ## Examples

      iex> usage = Pea.Usage.new(input: 1_000, cache_read: 500, output: 200)
      iex> message = Pea.Message.assistant([Pea.Content.text("ok")], usage: usage)
      iex> entry = Pea.Session.Entry.assistant_message(session_id: "s1", message: message)
      iex> context = Pea.Session.context([entry])
      iex> budget = Pea.Compactor.Budget.for_turn(context, context_window: 200_000)
      iex> {budget.window, budget.tokens}
      {200_000, 1_700}

  When no assistant message has usage, `:tokens` is `0`:

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hello there"))
      iex> Pea.Compactor.Budget.for_turn(Pea.Session.context([entry]), context_window: 200_000).tokens
      0
  """
  @spec for_turn(Context.t(), keyword()) :: t()
  def for_turn(%Context{} = context, opts) when is_list(opts) do
    opts
    |> Keyword.take([:context_window, :reserve])
    |> new()
    |> with_usage(last_usage(context.entries))
  end

  @doc """
  Sets `budget.tokens` to `Pea.Usage.total(usage)`, or returns `budget`
  unchanged when `usage` is `nil`.

  ## Examples

      iex> usage = Pea.Usage.new(input: 1000, cache_read: 500, output: 200)
      iex> Pea.Compactor.Budget.with_usage(Pea.Compactor.Budget.new(), usage).tokens
      1700

      iex> Pea.Compactor.Budget.new() |> Pea.Compactor.Budget.with_usage(nil) |> Map.fetch!(:tokens)
      0
  """
  @spec with_usage(t(), Usage.t() | nil) :: t()
  def with_usage(%__MODULE__{} = budget, nil), do: budget

  def with_usage(%__MODULE__{} = budget, %Usage{} = usage) do
    %{budget | tokens: Usage.total(usage)}
  end

  @doc """
  Returns the token threshold `max(window - reserve, 0)`, or `0` when
  `budget.window` is `nil`.

  ## Examples

      iex> Pea.Compactor.Budget.new(context_window: 200_000) |> Pea.Compactor.Budget.mark()
      160_000

      iex> Pea.Compactor.Budget.new(context_window: 10_000, reserve: 16_000) |> Pea.Compactor.Budget.mark()
      0
  """
  @spec mark(t()) :: non_neg_integer()
  def mark(%__MODULE__{window: nil}), do: 0

  def mark(%__MODULE__{window: window, reserve: reserve})
      when is_integer(window) and is_integer(reserve) do
    max(window - reserve, 0)
  end

  @doc """
  Returns `mark(budget) - budget.tokens` (negative when `budget.tokens` exceeds
  `mark(budget)`).

  ## Examples

      iex> usage = Pea.Usage.new(input: 150_000, output: 900)
      iex> Pea.Compactor.Budget.new(context_window: 200_000)
      ...> |> Pea.Compactor.Budget.with_usage(usage)
      ...> |> Pea.Compactor.Budget.remaining()
      9_100

      iex> Pea.Compactor.Budget.new() |> Pea.Compactor.Budget.remaining()
      0
  """
  @spec remaining(t()) :: integer()
  def remaining(%__MODULE__{tokens: tokens} = budget) when is_integer(tokens) do
    mark(budget) - tokens
  end

  @doc """
  Returns `true` when `budget.tokens > mark(budget)`, or `false` when
  `budget.window` is `nil`.

  ## Examples

      iex> budget = Pea.Compactor.Budget.new(context_window: 200_000)
      iex> Pea.Compactor.Budget.over?(budget)
      false

      iex> usage = Pea.Usage.new(input: 160_000, output: 1)
      iex> budget = Pea.Compactor.Budget.new(context_window: 200_000) |> Pea.Compactor.Budget.with_usage(usage)
      iex> Pea.Compactor.Budget.over?(budget)
      true

      iex> budget = Pea.Compactor.Budget.new() |> Pea.Compactor.Budget.with_usage(Pea.Usage.new(input: 999_999))
      iex> Pea.Compactor.Budget.over?(budget)
      false
  """
  @spec over?(t()) :: boolean()
  def over?(%__MODULE__{window: nil}), do: false

  def over?(%__MODULE__{tokens: tokens} = budget) when is_integer(tokens) do
    tokens > mark(budget)
  end

  defp last_usage(entries) do
    entries
    |> Enum.reverse()
    |> Enum.find_value(fn
      %AssistantMessage{message: %{usage: %Usage{} = usage}} ->
        if Usage.total(usage) > 0, do: usage

      _entry ->
        nil
    end)
  end
end
