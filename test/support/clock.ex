defmodule Pea.Test.Clock do
  @moduledoc """
  One way to time a call, for tests that assert on how long something took.

  Copied per suite before it lived here: the API request tests and the bash tool's
  tests each kept their own `System.monotonic_time/1` pair. One copy, imported, so
  the next test with a deadline to prove does not make another — the same trade
  `Pea.Test.Files` makes.
  """

  @doc """
  Runs `fun` and returns `{outcome, elapsed_ms}`.

  The outcome comes back too, so a test asserting on both what happened and how
  fast it happened does not have to smuggle the result out of the closure.
  """
  @spec timed((-> result)) :: {result, integer()} when result: var
  def timed(fun) do
    start = System.monotonic_time(:millisecond)
    outcome = fun.()

    {outcome, System.monotonic_time(:millisecond) - start}
  end
end
