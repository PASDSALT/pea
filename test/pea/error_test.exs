defmodule Pea.ErrorTest do
  use ExUnit.Case, async: true

  alias Pea.Error

  doctest Pea.Error
  doctest Pea.API.Event

  describe "new/2" do
    test "requires a type and carries the optional fields" do
      error =
        Error.new(:rate_limited,
          status: 429,
          provider_code: "ThrottlingException",
          message: "slow down",
          request_id: "abc-123"
        )

      assert error.type == :rate_limited
      assert error.status == 429
      assert error.request_id == "abc-123"
      assert error.detail == nil
    end
  end
end
