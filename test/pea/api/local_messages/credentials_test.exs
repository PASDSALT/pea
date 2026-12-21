defmodule Pea.API.LocalMessages.CredentialsTest do
  @moduledoc """
  The credentials module in Pea where no credentials is a success.

  An `{:error, :missing_credentials}` sneaking back in would make Pea refuse to talk
  to a correctly configured local Messages server. The resolver's branches are
  asserted in `Pea.API.CredentialsTest`. What is here is this module's own: the
  polarity and what `inspect/1` shows.
  """

  use ExUnit.Case, async: true

  alias Pea.API.LocalMessages.Credentials

  doctest Pea.API.LocalMessages.Credentials

  describe "resolve/0" do
    test "no credentials in config is an empty struct, not an error" do
      assert {:ok, nil} = Credentials.resolve()
    end
  end

  describe "the struct" do
    test "inspect/1 renders no field at all" do
      # The VM formats process arguments into crash reports. The cost: token: nil is
      # a legitimate value, so "did my key get picked up?" is answered by reading the
      # field, not by printing the struct.
      credentials = %Credentials{token: "k-secret"}

      assert inspect(credentials) == "#Pea.API.LocalMessages.Credentials<...>"
      refute inspect(credentials, limit: :infinity) =~ "k-secret"
    end
  end
end
