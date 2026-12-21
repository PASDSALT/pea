defmodule Pea.Compactor.ShippedTest do
  use ExUnit.Case, async: true

  alias Pea.Compactor.SpillToFile
  alias Pea.Compactor.Summary

  # The strategies this build ships, written out here rather than read from the
  # library, because a session's strategy is whatever its host passed. So this
  # attribute is a third strategy's only reminder to come back, and every test
  # below is driven off it.
  @shipped [Summary, SpillToFile]

  describe "conformance" do
    # The name goes into the log as a string and is how a host names the strategy,
    # so two strategies sharing one would be indistinguishable in both places.
    test "name/0 is a distinct string per strategy" do
      names = Enum.map(@shipped, & &1.name())

      assert Enum.all?(names, &is_binary/1)
      assert Enum.uniq(names) == names
      assert names == ["summary", "spill_to_file"]
    end

    # No shipped strategy has a required option: without a window it never compacts
    # on its own, and the rest fall back at the point of use rather than at start.
    test "options/0 is a schema that accepts no options at all" do
      for compactor <- @shipped do
        assert {:ok, _} = NimbleOptions.validate([], compactor.options())
      end

      assert Keyword.keys(Summary.options()) == [
               :context_window,
               :reserve,
               :model,
               :prompt,
               :max_tokens
             ]

      assert Keyword.keys(SpillToFile.options()) == [:context_window, :reserve, :dir, :env]
    end

    # The schema describes what the shipped strategies read, so a configuration the
    # guides show must pass it.
    test "options/0 accepts what the guides pass" do
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")

      assert {:ok, _} =
               NimbleOptions.validate(
                 [context_window: 200_000, model: model],
                 Summary.options()
               )

      assert {:ok, _} =
               NimbleOptions.validate(
                 [context_window: 200_000, dir: "/var/pea"],
                 SpillToFile.options()
               )

      assert {:error, %NimbleOptions.ValidationError{}} =
               NimbleOptions.validate([context_window: 0], Summary.options())
    end
  end
end
