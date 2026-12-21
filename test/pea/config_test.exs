defmodule Pea.ConfigTest do
  use ExUnit.Case, async: true

  doctest Pea.Config

  test "reads the test environment's configured values" do
    # Empty rather than absent: the pool's values live in Pea.API.HTTP, and a suite
    # that sized the pool here would size it for every test at once.
    assert Pea.Config.http_pools() == %{}
    assert Pea.Config.pool_timeout() == 5_000
    # nil rather than LocalMessages's default: the default lives in
    # `Pea.API.LocalMessages`, and a value here would redirect every call that
    # passes no `:base_url` of its own for the whole suite.
    assert Pea.Config.provider(Pea.API.LocalMessages, :base_url) == nil
    assert Pea.Config.provider(Pea.API.LocalMessages, :missing, :default) == :default
    assert Pea.Config.receive_timeout() == 1_000
    assert Pea.Config.default_storage_ttl() == :timer.hours(1)
  end
end
