defmodule Pea.StorageTest do
  use ExUnit.Case, async: true

  # The behaviour's contract is asserted by Pea.Storage.ConformanceTest, run
  # through each adapter's own test. What belongs here is only the dispatch
  # module's examples: each builds its own Memory table, so they are
  # deterministic and safe async.
  doctest Pea.Storage
  doctest Pea.Storage.ConformanceTest
end
