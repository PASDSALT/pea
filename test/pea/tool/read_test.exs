defmodule Pea.Tool.ReadTest do
  use ExUnit.Case, async: true

  import Pea.Test.Files

  import Bitwise

  alias Pea.Content
  alias Pea.Message
  alias Pea.Tool
  alias Pea.Tool.Context
  alias Pea.Tool.Read
  alias Pea.Tool.Read.Image

  doctest Pea.Tool.Read

  describe "spec/1" do
    test "names itself and requires a path" do
      spec = Read.spec([])

      assert spec.name == "read"
      assert spec.input_schema["required"] == ["path"]
      assert spec.input_schema["properties"]["path"]["type"] == "string"
    end
  end

  describe "execution_mode/0" do
    test "reads may overlap" do
      assert Read.execution_mode() == :parallel
    end
  end

  describe "execute/2, the arguments" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a path that is not a non-empty string is refused before execute/2", %{root: root} do
      context = Context.new(root: root, tool_call_id: "c1")

      for value <- [42, ["a"]] do
        result = Tool.run(Read, %{"path" => value}, context)

        assert result.error?

        assert Message.text(result) ==
                 ~s(read: invalid arguments:\n"path": value is not of type string)
      end

      assert Message.text(Tool.run(Read, %{"path" => ""}, context)) ==
               ~s(read: invalid arguments:\n"path": value length must be at least 1 but is 0)

      assert Message.text(Tool.run(Read, %{"file" => "mix.exs"}, context)) ==
               "read: invalid arguments:\nproperty 'path' is required"
    end

    # `..` is not the thing being refused — leaving the root is. A path that goes up
    # and comes back is a path inside the root, and refusing it on the spelling
    # would refuse "lib/../mix.exs" while allowing the symlink that actually escapes.
    test "a path that leaves the root and returns is inside it", %{root: root} do
      write!(root, "mix.exs", "defmodule A do\nend\n")

      assert read(root, "lib/../mix.exs") == {:ok, "defmodule A do\nend\n"}

      assert read(root, "lib/../../#{Path.basename(root)}/mix.exs") ==
               {:ok, "defmodule A do\nend\n"}
    end

    test "a path outside the root is read", %{root: root} do
      path = write!(root, "outside.txt", "found\n")
      inner = Path.join(root, "inner")

      assert read(inner, "../outside.txt") == {:ok, "found\n"}
      assert read(inner, path) == {:ok, "found\n"}
    end
  end

  describe "execute/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "reads a file whole, unadorned", %{root: root} do
      write!(root, "hello.txt", "hello, world\n")

      assert read(root, "hello.txt") == {:ok, "hello, world\n"}
    end

    # :file.read/2 answers :eof rather than "" for a file with no bytes, and an
    # empty file is a fact about the file, not a failure to read it.
    test "an empty file is empty content, not an error", %{root: root} do
      write!(root, "empty.txt", "")

      assert read(root, "empty.txt") == {:ok, ""}
    end

    test "a directory is not a regular file", %{root: root} do
      assert read(root, ".") == {:error, "read: #{root} is a directory, not a regular file"}
    end

    test "a missing file is a sentence naming the path", %{root: root} do
      assert read(root, "nope.txt") ==
               {:error, "read: #{root}/nope.txt: no such file or directory"}
    end

    test "a file exactly at the cap is not truncated", %{root: root} do
      write!(root, "exact.txt", String.duplicate("a", 10))

      assert read(root, "exact.txt", max_bytes: 10) == {:ok, String.duplicate("a", 10)}
    end

    # Both numbers, because "truncated" alone does not tell a model whether it has
    # most of the file or a thousandth of it, and that changes what it should do next.
    test "a file one byte over the cap is truncated to the cap, and says so", %{root: root} do
      write!(root, "over.txt", String.duplicate("a", 11))

      assert read(root, "over.txt", max_bytes: 10) ==
               {:ok, String.duplicate("a", 10) <> Tool.truncation_note(10, 11)}
    end

    # The finding this tool's moduledoc is about: the cap lands mid-sequence, and
    # the bytes it leaves are not valid UTF-8. Trimming them is what stops a text
    # file being reported as binary — and what stops content that cannot be JSON
    # encoded reaching the log or the wire.
    test "a cap falling mid-character leaves valid text", %{root: root} do
      write!(root, "cjk.txt", String.duplicate("日", 10))

      assert read(root, "cjk.txt", max_bytes: 10) == {:ok, "日日日" <> Tool.truncation_note(9, 30)}
    end

    # Exactly the partial sequence, not merely "no more than" it: the decoded prefix
    # is the longest valid one, so at a cap of N the content is every whole 3-byte
    # character that fits and nothing else.
    test "only the partial sequence is dropped", %{root: root} do
      write!(root, "cjk.txt", String.duplicate("日", 100))

      for max_bytes <- 4..12 do
        shown = div(max_bytes, 3) * 3

        assert read(root, "cjk.txt", max_bytes: max_bytes) ==
                 {:ok,
                  String.duplicate("日", div(max_bytes, 3)) <> Tool.truncation_note(shown, 300)}
      end
    end

    test "a binary file is refused, naming its size", %{root: root} do
      write!(root, "data.bin", <<0xFF, 0xFE, 0x00, 0xE0, 0x00>>)

      assert read(root, "data.bin") ==
               {:error, "read: #{root}/data.bin is 5 bytes of binary data, not text"}
    end

    # Distinct from the case above only in reaching the trim first: three dropped
    # bytes do not make a PNG valid, so the diagnosis must survive truncation.
    test "a truncated binary file is still binary", %{root: root} do
      write!(root, "image.png", :binary.copy(<<0xFF, 0xFE>>, 10))

      assert read(root, "image.png", max_bytes: 5) ==
               {:error, "read: #{root}/image.png is 20 bytes of binary data, not text"}
    end

    # Only the cap can cut a character in half, so a file read *whole* that ends
    # mid-sequence is a binary file that happens to end that way. Without the
    # `when truncated?` guards the first of these reports a 2-byte file as the cap
    # being too small, and the second drops two real bytes and claims a file read
    # whole was truncated.
    test "a file read whole that ends mid-sequence is binary, not truncated", %{root: root} do
      write!(root, "bare.bin", <<0xE6, 0x97>>)
      write!(root, "trailing.bin", "hello" <> <<0xE6, 0x97>>)

      assert read(root, "bare.bin") ==
               {:error, "read: #{root}/bare.bin is 2 bytes of binary data, not text"}

      assert read(root, "trailing.bin") ==
               {:error, "read: #{root}/trailing.bin is 7 bytes of binary data, not text"}
    end

    test "a cap too small for the first character says so", %{root: root} do
      write!(root, "cjk.txt", String.duplicate("日", 10))

      assert read(root, "cjk.txt", max_bytes: 2) ==
               {:error,
                "read: #{root}/cjk.txt: the first character does not fit in the 2-byte read limit"}
    end

    test "the default cap is 64 KiB", %{root: root} do
      write!(root, "big.txt", String.duplicate("a", 65_536 + 10))

      assert {:ok, text} = read(root, "big.txt")
      assert text == String.duplicate("a", 65_536) <> Tool.truncation_note(65_536, 65_546)
    end
  end

  describe "execute/2, images" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a png is a text block and an image block", %{root: root} do
      data = png(3, 2)
      write!(root, "dot.png", data)

      assert read(root, "dot.png") ==
               {:ok,
                [
                  Content.text(
                    "Image file #{root}/dot.png (image/png, 3x2, #{byte_size(data)} bytes)"
                  ),
                  Content.image(data, "image/png")
                ]}
    end

    test "the type comes from the first bytes, not the name", %{root: root} do
      write!(root, "mockup.txt", gif(10, 20))

      assert {:ok, [%Content.Text{text: note}, %Content.Image{mime_type: "image/gif"}]} =
               read(root, "mockup.txt")

      assert note =~ "(image/gif, 10x20, 13 bytes)"
    end

    test "an image over :max_image_bytes is refused", %{root: root} do
      write!(root, "dot.png", png(3, 2))

      assert {:error, message} = read(root, "dot.png", max_image_bytes: 10)

      assert message =~
               "dot.png is a #{byte_size(png(3, 2))}-byte image, over the 10-byte image limit"
    end

    test "an image over 8000 pixels on a side is refused", %{root: root} do
      write!(root, "wide.png", png_header(8001, 10))

      assert read(root, "wide.png") ==
               {:error,
                "read: #{root}/wide.png is 8001x10 pixels, over the 8000-pixel limit per side"}
    end

    test "an image whose header can't be read is refused", %{root: root} do
      write!(root, "cut.jpg", <<0xFF, 0xD8, 0xFF, 0xE0, 0x00>>)

      assert read(root, "cut.jpg") ==
               {:error,
                "read: #{root}/cut.jpg starts like image/jpeg, but its header can't be read"}
    end

    test "an image is refused when the session's model doesn't take images", %{root: root} do
      write!(root, "dot.png", png(3, 2))
      model = Pea.Model.new(Pea.API.LocalMessages, "m", input: [:text])
      context = Context.new(root: root, session_opts: [model: model])

      assert Read.execute(%{"path" => "dot.png"}, context) ==
               {:error,
                "read: #{root}/dot.png is an image, and the session's model doesn't take images"}
    end

    test "an image is read when the session's model takes images", %{root: root} do
      write!(root, "dot.png", png(3, 2))
      model = Pea.Model.new(Pea.API.LocalMessages, "m")
      context = Context.new(root: root, session_opts: [model: model])

      assert {:ok, [_note, %Content.Image{}]} = Read.execute(%{"path" => "dot.png"}, context)
    end

    test "an image is refused for a script", %{root: root} do
      write!(root, "dot.png", png(3, 2))

      assert script(root, "dot.png") ==
               {:error, "read: #{root}/dot.png is an image, and scripts can't receive images"}
    end
  end

  describe "Pea.Tool.Read.Image" do
    test "reads png, gif and webp dimensions" do
      assert Image.dimensions(png(3, 2)) == {:ok, {3, 2}}
      assert Image.dimensions(gif(10, 20)) == {:ok, {10, 20}}

      # Lossy: 14-bit sizes, with scale bits that are not part of the size.
      vp8 = <<0, 0, 0, 0x9D, 0x01, 0x2A, 640 ||| 0x4000::little-16, 480::little-16>>
      assert Image.dimensions(webp("VP8 ", vp8)) == {:ok, {640, 480}}

      # Lossless: 14-bit sizes minus one, packed into 32 bits.
      bits = 639 ||| 479 <<< 14
      assert Image.dimensions(webp("VP8L", <<0x2F, bits::little-32>>)) == {:ok, {640, 480}}

      # Extended: 24-bit sizes minus one.
      vp8x = <<0::32, 9999::little-24, 4999::little-24>>
      assert Image.dimensions(webp("VP8X", vp8x)) == {:ok, {10_000, 5000}}
    end

    test "walks a jpeg's segments to the frame, past EXIF" do
      exif = "Exif" <> <<0, 0>> <> :binary.copy(<<0>>, 100)

      jpeg =
        <<0xFF, 0xD8>> <>
          <<0xFF, 0xE1, byte_size(exif) + 2::16>> <>
          exif <>
          <<0xFF, 0xDB, 4::16, 0, 0>> <>
          <<0xFF, 0xC0, 17::16, 8, 600::16, 800::16, 3>> <> :binary.copy(<<0>>, 9)

      assert Image.mime_type(jpeg) == "image/jpeg"
      assert Image.dimensions(jpeg) == {:ok, {800, 600}}
    end

    test "a progressive jpeg's frame is read, and a huffman table is not a frame" do
      jpeg =
        <<0xFF, 0xD8, 0xFF, 0xC4, 4::16, 0, 0>> <>
          <<0xFF, 0xC2, 17::16, 8, 30::16, 40::16, 3>> <> :binary.copy(<<0>>, 9)

      assert Image.dimensions(jpeg) == {:ok, {40, 30}}
    end

    test "other files are not images" do
      assert Image.mime_type("defmodule A do") == nil
      assert Image.mime_type("") == nil
      assert Image.dimensions(<<0xFF, 0xD8>>) == :error
    end
  end

  describe "through Pea.Tool.run/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root, tool_call_id: "call_1")}
    end

    test "a relative path from the model is resolved and read", %{root: root, context: context} do
      write!(root, "notes.md", "# notes\n")

      result = Tool.run(Read, %{"path" => "notes.md"}, context)

      assert result.tool_name == "read"
      assert result.tool_call_id == "call_1"
      assert Message.text(result) == "# notes\n"
      refute result.error?
    end

    test "the truncation note reaches the model", %{root: root, context: context} do
      write!(root, "long.txt", String.duplicate("a", 100))
      context = %{context | opts: [max_bytes: 10]}

      result = Tool.run(Read, %{"path" => "long.txt"}, context)

      refute result.error?
      assert Message.text(result) == "aaaaaaaaaa\n... showing the first 10 of 100 bytes ...\n"
    end

    test "a missing file is an error result the model can act on", %{context: context} do
      result = Tool.run(Read, %{"path" => "nope.txt"}, context)

      assert result.error?
      assert Message.text(result) =~ "no such file or directory"
    end
  end

  describe "through Pea.Tool.call/3, for a script" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a file is data with its size", %{root: root} do
      write!(root, "notes.md", "# notes\n")

      assert script(root, "notes.md") ==
               {:ok, %{"content" => "# notes\n", "size" => 8, "truncated" => false}}
    end

    test "a file over the cap is cut with no note", %{root: root} do
      write!(root, "long.txt", String.duplicate("a", 100))

      assert script(root, "long.txt", codemode_max_bytes: 10) ==
               {:ok,
                %{"content" => String.duplicate("a", 10), "size" => 100, "truncated" => true}}
    end

    test "the default cap is 1 MiB, not the model's", %{root: root} do
      write!(root, "big.txt", String.duplicate("a", 1_048_576 + 10))

      assert {:ok, %{"content" => content, "size" => 1_048_586, "truncated" => true}} =
               script(root, "big.txt", max_bytes: 10)

      assert byte_size(content) == 1_048_576
    end

    test "the model's cap is untouched by the script's", %{root: root} do
      write!(root, "long.txt", String.duplicate("a", 100))

      assert read(root, "long.txt", max_bytes: 10, codemode_max_bytes: 1_000) ==
               {:ok, String.duplicate("a", 10) <> Tool.truncation_note(10, 100)}
    end

    test "an error is text", %{root: root} do
      assert script(root, "nope.txt") ==
               {:error, "read: #{root}/nope.txt: no such file or directory"}
    end

    test "reads a line range as structured data, respecting codemode_max_bytes", %{root: root} do
      write!(root, "lines.txt", "one\ntwo\nthree\nfour\n")

      assert Tool.call(
               Read,
               %{"path" => "lines.txt", "start_line" => 2, "end_line" => 3},
               Context.new(root: root, tool_call_id: "c1-1")
             ) == {:ok, %{"content" => "two\nthree\n", "size" => 10, "truncated" => false}}

      assert Tool.call(
               Read,
               %{"path" => "lines.txt", "start_line" => 2, "end_line" => 3},
               Context.new(
                 root: root,
                 tool_call_id: "c1-2",
                 opts: [max_bytes: 2, codemode_max_bytes: 5]
               )
             ) == {:ok, %{"content" => "two\nt", "size" => 10, "truncated" => true}}
    end
  end

  describe "execute/2, line ranges" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "reads an inclusive 1-based range unadorned, preserving line endings", %{root: root} do
      write!(root, "lines.txt", "one\ntwo\nthree\nfour\n")

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 2, "end_line" => 3}) ==
               {:ok, "two\nthree\n"}

      write!(root, "crlf.txt", "a\r\nb\r\nc")

      assert read_args(root, %{"path" => "crlf.txt", "start_line" => 2, "end_line" => 3}) ==
               {:ok, "b\r\nc"}
    end

    test "start_line alone reads to EOF and end_line alone reads from line 1", %{root: root} do
      write!(root, "lines.txt", "one\ntwo\nthree\nfour\n")

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 3}) ==
               {:ok, "three\nfour\n"}

      assert read_args(root, %{"path" => "lines.txt", "end_line" => 2}) ==
               {:ok, "one\ntwo\n"}

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 3, "end_line" => 99}) ==
               {:ok, "three\nfour\n"}
    end

    test "handles a single-line file without a trailing newline and an empty file", %{root: root} do
      write!(root, "single.txt", "only")

      assert read_args(root, %{"path" => "single.txt", "start_line" => 1, "end_line" => 1}) ==
               {:ok, "only"}

      assert read_args(root, %{"path" => "single.txt", "start_line" => 2}) ==
               {:error, "read: #{root}/single.txt has 1 lines, so start_line 2 is past the end"}

      write!(root, "empty.txt", "")

      assert read_args(root, %{"path" => "empty.txt", "start_line" => 1, "end_line" => 5}) ==
               {:ok, ""}

      assert read_args(root, %{"path" => "empty.txt", "end_line" => 5}) == {:ok, ""}

      assert read_args(root, %{"path" => "empty.txt", "start_line" => 2}) ==
               {:error, "read: #{root}/empty.txt has 0 lines, so start_line 2 is past the end"}
    end

    test "refuses non-positive lines, start_line > end_line, and start_line past EOF", %{
      root: root
    } do
      write!(root, "lines.txt", "one\ntwo\n")

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 0}) ==
               {:error, "read: start_line must be a positive integer, got 0"}

      assert read_args(root, %{"path" => "lines.txt", "end_line" => 0}) ==
               {:error, "read: end_line must be a positive integer, got 0"}

      assert read_args(root, %{"path" => "lines.txt", "start_line" => -1}) ==
               {:error, "read: start_line must be a positive integer, got -1"}

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 4, "end_line" => 2}) ==
               {:error, "read: start_line (4) must be <= end_line (2)"}

      assert read_args(root, %{"path" => "lines.txt", "start_line" => 3}) ==
               {:error, "read: #{root}/lines.txt has 2 lines, so start_line 3 is past the end"}
    end

    test "truncates a slice over max_bytes on a UTF-8 boundary and refuses cap_too_small", %{
      root: root
    } do
      write!(root, "cjk.txt", "skip\n" <> String.duplicate("日", 10) <> "\n")

      assert read_args(
               root,
               %{"path" => "cjk.txt", "start_line" => 2, "end_line" => 2},
               max_bytes: 10
             ) == {:ok, "日日日" <> Tool.truncation_note(9, 31)}

      assert read_args(
               root,
               %{"path" => "cjk.txt", "start_line" => 2, "end_line" => 2},
               max_bytes: 1
             ) ==
               {:error,
                "read: #{root}/cjk.txt: the first character does not fit in the 1-byte read limit"}
    end

    test "refuses binary files, images, and files over max_range_file_bytes", %{root: root} do
      write!(root, "data.bin", <<0xFF, 0xFE, 0x00, 0xE0, 0x00>>)

      assert read_args(root, %{"path" => "data.bin", "start_line" => 1}) ==
               {:error, "read: #{root}/data.bin is 5 bytes of binary data, not text"}

      write!(root, "red.png", png(1, 1))

      assert read_args(root, %{"path" => "red.png", "start_line" => 1}) ==
               {:error,
                "read: #{root}/red.png is an image; start_line and end_line apply only to text files"}

      write!(root, "big.txt", String.duplicate("a\n", 20))

      assert read_args(
               root,
               %{"path" => "big.txt", "start_line" => 1},
               max_range_file_bytes: 10
             ) ==
               {:error,
                "read: #{root}/big.txt is 40 bytes, over the 10-byte limit for line-range reads"}
    end

    test "rejects invalid start_line/end_line and treats nil as omitted via schema", %{
      root: root
    } do
      write!(root, "a.txt", "hello\n")
      context = Context.new(root: root, tool_call_id: "c1")

      for bad <- [0, -1, 1.5, "1"] do
        assert Tool.run(Read, %{"path" => "a.txt", "start_line" => bad}, context).error?
        assert Tool.run(Read, %{"path" => "a.txt", "end_line" => bad}, context).error?
      end

      result = Tool.run(Read, %{"path" => "a.txt", "start_line" => nil}, context)
      refute result.error?
      assert Message.text(result) == "hello\n"
    end
  end

  defp read_args(root, args, opts \\ []) do
    Read.execute(args, Context.new(root: root, opts: opts))
  end

  defp script(root, path, opts \\ []) do
    Tool.call(Read, %{"path" => path}, Context.new(root: root, tool_call_id: "c1-1", opts: opts))
  end

  defp read(root, path, opts \\ []) do
    Read.execute(%{"path" => path}, Context.new(root: root, opts: opts))
  end

  # A real 8-bit RGB png, every pixel red.
  defp png(width, height) do
    row = <<0>> <> :binary.copy(<<255, 0, 0>>, width)
    pixels = :zlib.compress(:binary.copy(row, height))

    png_header(width, height) <> png_chunk("IDAT", pixels) <> png_chunk("IEND", "")
  end

  defp png_header(width, height) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      png_chunk("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>)
  end

  defp png_chunk(type, data) do
    <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
  end

  defp gif(width, height), do: <<"GIF89a", width::little-16, height::little-16, 0, 0, 0>>

  defp webp(fourcc, payload) do
    chunk = fourcc <> <<byte_size(payload)::little-32>> <> payload
    "RIFF" <> <<byte_size(chunk) + 4::little-32>> <> "WEBP" <> chunk
  end
end
