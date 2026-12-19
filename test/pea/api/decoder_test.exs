defmodule Pea.API.DecoderTest do
  @moduledoc """
  `Pea.API.Decoder` is mostly a behaviour, and the two modules implementing it have
  suites of their own. What is here is its one piece of code: the lift from a
  framing's bare `{reason, detail}` into the `Pea.Error` both implementations owe
  `Pea.API.Request`, which they used to carry a copy of each.
  """

  use ExUnit.Case, async: true

  alias Pea.API.Decoder

  doctest Decoder

  describe "protocol_error/1" do
    test "names the reason in the message and keeps the detail under it" do
      error = Decoder.protocol_error({:buffer_too_large, %{length: 9_000_000, max: 8_388_608}})

      assert error.type == :protocol
      assert error.message =~ "buffer_too_large"

      # The reason lands in the detail as well as the message, because a caller
      # matching on it should not have to parse prose.
      assert error.detail.reason == :buffer_too_large
      assert error.detail.length == 9_000_000
    end

    test "a reason already present in the detail is overwritten by the tuple's" do
      # Not a case any framing produces, but the merge direction is worth pinning:
      # the tuple's tag is the reason, and a detail key of the same name does not
      # get to disagree with it.
      error = Decoder.protocol_error({:message_checksum, %{reason: :something_else}})

      assert error.detail.reason == :message_checksum
    end
  end
end
