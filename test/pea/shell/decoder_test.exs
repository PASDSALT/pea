defmodule Pea.Shell.DecoderTest do
  use ExUnit.Case, async: true

  alias Pea.Shell.Decoder

  doctest Pea.Shell.Decoder

  describe "flush/1" do
    test "joins reads in order" do
      decoder = Decoder.new() |> Decoder.buffer("a") |> Decoder.buffer("b") |> Decoder.buffer("c")

      assert {"abc", _decoder} = Decoder.flush(decoder)
    end

    test "a character split across three reads is held until it is whole" do
      decoder = Decoder.buffer(Decoder.new(), <<0xE6>>)
      assert {"", decoder} = Decoder.flush(decoder)

      decoder = Decoder.buffer(decoder, <<0x97>>)
      assert {"", decoder} = Decoder.flush(decoder)

      decoder = Decoder.buffer(decoder, <<0xA5>>)
      assert {"日", _decoder} = Decoder.flush(decoder)
    end

    test "replaces bad bytes" do
      assert {"a�", _decoder} = Decoder.flush(Decoder.buffer(Decoder.new(), <<"a", 0x80>>))
    end
  end

  describe "finish/1" do
    test "with nothing held is empty" do
      assert Decoder.finish(Decoder.new()) == {"", Decoder.new()}
    end

    test "replaces a held sequence and clears it" do
      decoder = Decoder.buffer(Decoder.new(), <<"a", 0xE6>>)

      assert {"a�", %Decoder{held: ""}} = Decoder.finish(decoder)
    end
  end
end
