defmodule Pea.Shell.Decoder do
  @moduledoc false
  # Decodes a port's reads into valid UTF-8 text. `buffer/2` takes each read.
  # `flush/1` returns the text so far and holds back a character split across reads.
  # `finish/1` returns the rest after the port has exited.

  defstruct buffered: [], held: ""

  @type t :: %__MODULE__{buffered: [binary()], held: binary()}

  @doc "Returns an empty accumulator."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Adds one read."
  @spec buffer(t(), binary()) :: t()
  def buffer(%__MODULE__{buffered: buffered} = decoder, bytes) when is_binary(bytes) do
    %{decoder | buffered: [bytes | buffered]}
  end

  @doc """
  Returns the buffered reads as text and clears them.

  An incomplete UTF-8 sequence at the end is held for the next flush. Returns `""`
  with nothing buffered.

  ## Examples

      iex> decoder = Pea.Shell.Decoder.buffer(Pea.Shell.Decoder.new(), <<"a", 0xE6>>)
      iex> {"a", decoder} = Pea.Shell.Decoder.flush(decoder)
      iex> {"日", _decoder} = Pea.Shell.Decoder.flush(Pea.Shell.Decoder.buffer(decoder, <<0x97, 0xA5>>))
      iex> Pea.Shell.Decoder.flush(Pea.Shell.Decoder.new())
      {"", %Pea.Shell.Decoder{}}
  """
  @spec flush(t()) :: {String.t(), t()}
  def flush(%__MODULE__{buffered: []} = decoder), do: {"", decoder}

  def flush(%__MODULE__{buffered: buffered, held: held} = decoder) do
    {text, held, _replaced} =
      Pea.Shell.decode(IO.iodata_to_binary([held | Enum.reverse(buffered)]))

    {text, %{decoder | buffered: [], held: held}}
  end

  @doc """
  Flushes, with a held sequence replaced by `Pea.Shell.replacement/0`.

  Call it after the port's exit status.

  ## Examples

      iex> decoder = Pea.Shell.Decoder.buffer(Pea.Shell.Decoder.new(), <<"a", 0xE6>>)
      iex> Pea.Shell.Decoder.finish(decoder)
      {"a�", %Pea.Shell.Decoder{}}
  """
  @spec finish(t()) :: {String.t(), t()}
  def finish(%__MODULE__{} = decoder) do
    case flush(decoder) do
      {text, %{held: ""} = decoder} -> {text, decoder}
      {text, decoder} -> {text <> Pea.Shell.replacement(), %{decoder | held: ""}}
    end
  end
end
