defmodule Pea.UsageTest do
  use ExUnit.Case, async: true

  alias Pea.Usage

  doctest Pea.Usage

  describe "total/1" do
    test "sums the four billed buckets" do
      usage = Usage.new(input: 10_000, output: 2_000, cache_read: 100_000, cache_write: 40_000)

      assert Usage.total(usage) == 152_000
    end

    test "excludes reasoning, which the provider already counted inside output" do
      # Adding it would count the same tokens twice, and the sum is what
      # `Pea.Compactor.Budget.with_usage/2` records — so the double count would land in
      # a compaction decision rather than staying a display quirk.
      without = Usage.new(output: 1_000)
      with_reasoning = Usage.new(output: 1_000, reasoning: 900)

      assert Usage.total(without) == Usage.total(with_reasoning)
      assert with_reasoning.reasoning == 900
    end

    test "an empty record totals zero" do
      assert Usage.total(Usage.new()) == 0
    end
  end
end
