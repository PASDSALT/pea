defmodule Pea.Usage do
  @moduledoc """
  Token counts for a model call, carried on `Pea.Message.Assistant` and
  `Pea.Session.Entry.Compaction`.

  ## Examples

      iex> usage = Pea.Usage.new(input: 1000, cache_read: 500, output: 200)
      iex> Pea.Usage.total(usage)
      1700
  """

  defstruct input: 0,
            output: 0,
            cache_read: 0,
            cache_write: 0,
            reasoning: 0

  @typedoc """
  One call's token counts. Every field defaults to `0`.

    * `:input` - tokens in the request, not counting cache reads or writes.
    * `:output` - tokens generated, including `:reasoning`.
    * `:cache_read` - input tokens served from the provider's prompt cache.
    * `:cache_write` - input tokens written to the provider's prompt cache.
    * `:reasoning` - the share of `:output` spent thinking.
  """
  @type t :: %__MODULE__{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          reasoning: non_neg_integer()
        }

  @doc """
  Builds a `Pea.Usage` struct.

  ## Options

    * `:input` - non-negative integer. Defaults to `0`.
    * `:output` - non-negative integer. Defaults to `0`.
    * `:cache_read` - non-negative integer. Defaults to `0`.
    * `:cache_write` - non-negative integer. Defaults to `0`.
    * `:reasoning` - non-negative integer. Defaults to `0`.

  ## Examples

      iex> Pea.Usage.new().input
      0

      iex> Pea.Usage.new(input: 12, output: 3).input
      12
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []), do: struct!(%__MODULE__{}, opts)

  @doc """
  Sums `:input`, `:output`, `:cache_read`, and `:cache_write`.

  `:reasoning` is already counted in `:output`.

  ## Examples

      iex> Pea.Usage.total(Pea.Usage.new(input: 1000, cache_read: 500, output: 200))
      1700

      iex> Pea.Usage.total(Pea.Usage.new(output: 50, reasoning: 40))
      50
  """
  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{input: input, output: output, cache_read: read, cache_write: write})
      when is_integer(input) and is_integer(output) and is_integer(read) and is_integer(write) do
    input + output + read + write
  end
end
