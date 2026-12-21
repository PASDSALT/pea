defmodule Pea.API.CredentialsTest do
  @moduledoc """
  The one resolver every bearer-token provider delegates to.

  Each provider's own suite asserts its polarity. The branches are asserted once,
  here and in the doctests. The config branch reads a probe provider's key, so no
  other suite's provider is touched and this one stays async.
  """

  use ExUnit.Case, async: true

  alias Pea.API.Credentials
  alias Pea.API.LocalMessages

  doctest Pea.API.Credentials

  @provider Pea.API.CredentialsTest.Probe

  describe "resolve/2" do
    test "config :pea, provider, credentials: is returned" do
      configured = %LocalMessages.Credentials{token: "from-config"}
      Application.put_env(:pea, @provider, credentials: configured)
      on_exit(fn -> Application.delete_env(:pea, @provider) end)

      assert Credentials.resolve(@provider, false) == {:ok, configured}
    end

    test "a configured value is returned whatever its shape" do
      Application.put_env(:pea, @provider, credentials: "sk-in-config")
      on_exit(fn -> Application.delete_env(:pea, @provider) end)

      assert Credentials.resolve(@provider, true) == {:ok, "sk-in-config"}
    end

    test "required names the provider and the config key in the message" do
      assert {:error, error} = Credentials.resolve(@provider, true)

      assert error.type == :missing_credentials
      assert error.message =~ inspect(@provider)
      assert error.message =~ "config :pea, #{inspect(@provider)}, credentials:"
      refute error.message =~ "fnox"
      assert error.detail == %{provider: @provider}
    end

    test "not required returns nil" do
      assert Credentials.resolve(@provider, false) == {:ok, nil}
    end
  end
end
