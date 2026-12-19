defmodule Pea.Tool.Read.Image do
  @moduledoc false
  # Detects PNG, JPEG, GIF, and WebP files from their magic bytes and parses
  # their header dimensions.

  import Bitwise

  @head_bytes 16

  @doc "Returns the number of leading bytes `mime_type/1` inspects."
  @spec head_bytes() :: pos_integer()
  def head_bytes, do: @head_bytes

  @doc "Returns the MIME type for a file prefix `head`, or `nil`."
  @spec mime_type(binary()) :: String.t() | nil
  def mime_type(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: "image/png"
  def mime_type(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def mime_type(<<"GIF87a", _::binary>>), do: "image/gif"
  def mime_type(<<"GIF89a", _::binary>>), do: "image/gif"
  def mime_type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  def mime_type(_head), do: nil

  @doc "Returns `{:ok, {width, height}}` in pixels from an image binary, or `:error`."
  @spec dimensions(binary()) :: {:ok, {pos_integer(), pos_integer()}} | :error
  def dimensions(<<137, 80, 78, 71, 13, 10, 26, 10, _::32, "IHDR", w::32, h::32, _::binary>>),
    do: ok(w, h)

  def dimensions(<<0xFF, 0xD8, rest::binary>>), do: jpeg(rest)

  def dimensions(<<"GIF8", v, "a", w::little-16, h::little-16, _::binary>>) when v in [?7, ?9],
    do: ok(w, h)

  def dimensions(<<"RIFF", _::32, "WEBP", chunk::binary>>), do: webp(chunk)
  def dimensions(_bytes), do: :error

  # Lossy VP8: 3-byte frame tag, start code 0x9D 0x01 0x2A, then 14-bit sizes (top 2 bits are scale).
  defp webp(<<"VP8 ", _::32, _tag::24, 0x9D, 0x01, 0x2A, w::little-16, h::little-16, _::binary>>),
    do: ok(w &&& 0x3FFF, h &&& 0x3FFF)

  # Lossless VP8L: signature 0x2F, then packed 14-bit width - 1 and height - 1.
  defp webp(<<"VP8L", _::32, 0x2F, bits::little-32, _::binary>>),
    do: ok((bits &&& 0x3FFF) + 1, (bits >>> 14 &&& 0x3FFF) + 1)

  # Extended VP8X: 4-byte flags/reserved, then 24-bit width - 1 and height - 1.
  defp webp(<<"VP8X", _::32, _::32, w::little-24, h::little-24, _::binary>>),
    do: ok(w + 1, h + 1)

  defp webp(_chunk), do: :error

  # Scans JPEG segments until the first SOF marker (0xC0..0xCF except 0xC4 DHT, 0xC8 JPG, 0xCC DAC).
  defp jpeg(<<0xFF, 0xFF, _::binary>> = bytes),
    do: jpeg(binary_part(bytes, 1, byte_size(bytes) - 1))

  defp jpeg(<<0xFF, marker, _len::16, _precision, h::16, w::16, _::binary>>)
       when marker in 0xC0..0xCF and marker not in [0xC4, 0xC8, 0xCC],
       do: ok(w, h)

  defp jpeg(<<0xFF, marker, rest::binary>>) when marker in 0xD0..0xD7 or marker == 0x01,
    do: jpeg(rest)

  defp jpeg(<<0xFF, _marker, len::16, rest::binary>>)
       when len >= 2 and byte_size(rest) >= len - 2,
       do: jpeg(binary_part(rest, len - 2, byte_size(rest) - len + 2))

  defp jpeg(_bytes), do: :error

  defp ok(w, h) when w > 0 and h > 0, do: {:ok, {w, h}}
  defp ok(_w, _h), do: :error
end
