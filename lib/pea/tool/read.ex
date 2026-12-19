defmodule Pea.Tool.Read do
  @name "read"

  @default_max_bytes 65_536
  @default_codemode_max_bytes 1_048_576
  @default_max_range_file_bytes 10_485_760
  @default_max_image_bytes 3_750_000
  @max_image_side 8000

  @options [
    max_bytes: [
      type: :pos_integer,
      default: @default_max_bytes,
      doc: "Maximum bytes read from a text file for the model."
    ],
    codemode_max_bytes: [
      type: :pos_integer,
      default: @default_codemode_max_bytes,
      doc: "Maximum bytes read from a text file when `context.caller` is `:codemode`."
    ],
    max_range_file_bytes: [
      type: :pos_integer,
      default: @default_max_range_file_bytes,
      doc: "Maximum file size in bytes when reading a line range."
    ],
    max_image_bytes: [
      type: :pos_integer,
      default: @default_max_image_bytes,
      doc: "Maximum image file size in bytes."
    ]
  ]

  @moduledoc """
  Reads a text file or a PNG, JPEG, GIF, or WebP image from the session's env.

  `"path"` is resolved against `context.root` with `Pea.Tool.FS.resolve/2`.

      context = Pea.Tool.Context.new(root: "/app", tool_call_id: "c1")

      Pea.Tool.Read.execute(%{"path" => "mix.exs"}, context)
      #=> {:ok, "defmodule Pea.MixProject do\\n  use Mix.Project\\n..."}

      Pea.Tool.Read.execute(%{"path" => "nope.ex"}, context)
      #=> {:error, "read: /app/nope.ex: no such file or directory"}

      Pea.Tool.call(Pea.Tool.Read, %{"path" => "mix.exs"}, context)
      #=> {:ok, %{"content" => "defmodule Pea.MixProject do\\n...", "size" => 2310, "truncated" => false}}

  When a text file exceeds `:max_bytes`, the returned text ends with
  `Pea.Tool.truncation_note/3`:

      context = Pea.Tool.Context.new(root: "/app", opts: [max_bytes: 4])

      Pea.Tool.Read.execute(%{"path" => "big.log"}, context)
      #=> {:ok, "abcd\\n... showing the first 4 of 400 bytes ...\\n"}

  ## Options

  #{NimbleOptions.docs(@options)}

  ## Images

  An image file returns a `[%Pea.Content.Text{}, %Pea.Content.Image{}]` list.
  Image format is detected from the file's magic bytes.

      Pea.Tool.Read.execute(%{"path" => "mockup.png"}, context)
      #=> {:ok, [
      #=>   %Pea.Content.Text{text: "Image file /app/mockup.png (image/png, 1200x800, 341 KB)"},
      #=>   %Pea.Content.Image{mime_type: "image/png", data: <<137, 80, 78, 71, ...>>}
      #=> ]}

  Refuses an image over `:max_image_bytes`, over #{@max_image_side} pixels on a
  side, when the session's model does not accept `:image` input
  (`Pea.Model.input?/2`), or when `context.caller` is `:codemode`.
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Tool.Context
  alias Pea.Tool.FS
  alias Pea.Tool.Read.Image

  @description """
  Read a file from the filesystem. A text file comes back as text. A png, jpeg, gif or
  webp file comes back as an image you can see.

  The path may be absolute, or relative to the session's root directory. Pass optional
  1-based `start_line` and `end_line` (both inclusive) to read a slice of a text file
  without loading the whole file. Any other binary file is reported as an error. A very
  large text file or slice is truncated, and the reply says so.
  """

  @output_schema %{
    "type" => "object",
    "properties" => %{
      "content" => %{"type" => "string"},
      "size" => %{"type" => "integer", "minimum" => 0},
      "truncated" => %{"type" => "boolean"}
    },
    "required" => ["content", "size", "truncated"]
  }

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(
      @name,
      String.trim(@description),
      %{
        "type" => "object",
        "properties" => %{
          "path" => FS.path_property(),
          "start_line" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "First 1-based line to return (inclusive)."
          },
          "end_line" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "Last 1-based line to return (inclusive)."
          }
        },
        "required" => ["path"]
      },
      output_schema: @output_schema
    )
  end

  @doc """
  Returns `:parallel`.
  """
  @impl Pea.Tool
  def execution_mode, do: :parallel

  @impl Pea.Tool
  def options, do: @options

  @doc """
  Reads the file at `"path"`.

  For `:model` callers, returns `{:ok, text}` (with `Pea.Tool.truncation_note/3`
  appended when truncated) or `{:ok, [text_block, image_block]}` for an image.
  For `:codemode` callers, returns
  `{:ok, %{"content" => text, "size" => bytes, "truncated" => boolean}}`.

  Returns `{:error, message}` for an unreadable path, non-regular file, binary
  file, or rejected image.
  """
  @impl Pea.Tool
  def execute(%{"path" => path} = arguments, %Context{} = context) do
    range = {Map.get(arguments, "start_line"), Map.get(arguments, "end_line")}

    case read(FS.resolve(path, context), range, context) do
      {:ok, read} -> {:ok, render(read, context.caller)}
      {:error, reason} -> {:error, "#{@name}: " <> describe(reason)}
    end
  end

  defp read(_path, {start_line, _end_line}, _context)
       when is_integer(start_line) and start_line < 1 do
    {:error, {:invalid_line, :start_line, start_line}}
  end

  defp read(_path, {_start_line, end_line}, _context)
       when is_integer(end_line) and end_line < 1 do
    {:error, {:invalid_line, :end_line, end_line}}
  end

  defp read(_path, {start_line, end_line}, _context)
       when is_integer(start_line) and is_integer(end_line) and start_line > end_line do
    {:error, {:invalid_range, start_line, end_line}}
  end

  defp read(path, range, context) when is_binary(path) do
    env = Context.env(context)

    with {:ok, %{size: size}} <- FS.stat(env, path),
         {:ok, head} <- FS.read(env, path, Image.head_bytes()) do
      case {Image.mime_type(head), range} do
        {nil, {nil, nil}} -> read(env, path, size, max_bytes(context))
        {nil, range} -> read_range(env, path, size, range, context)
        {mime_type, {nil, nil}} -> read_image(env, path, mime_type, size, context)
        {_mime_type, _range} -> {:error, {:range_on_image, path}}
      end
    end
  end

  defp read_range(env, path, size, {start_line, end_line}, context) do
    max_file_bytes = Context.opt(context, :max_range_file_bytes, @default_max_range_file_bytes)

    if size > max_file_bytes do
      {:error, {:range_file_too_large, path, size, max_file_bytes}}
    else
      with {:ok, bytes} <- FS.read(env, path, max_file_bytes + 1),
           :ok <- within_range_limit(path, bytes, size, max_file_bytes),
           :ok <- valid_utf8(path, bytes, byte_size(bytes)),
           {:ok, slice} <- slice_lines(path, bytes, start_line, end_line) do
        cap_slice(path, slice, max_bytes(context))
      end
    end
  end

  defp within_range_limit(path, bytes, stat_size, max_file_bytes) do
    actual = byte_size(bytes)

    if actual > max_file_bytes,
      do: {:error, {:range_file_too_large, path, max(stat_size, actual), max_file_bytes}},
      else: :ok
  end

  defp valid_utf8(path, bytes, size) do
    if String.valid?(bytes), do: :ok, else: {:error, {:binary_file, path, size}}
  end

  defp slice_lines(_path, "", start_line, _end_line) when start_line in [nil, 1], do: {:ok, ""}

  defp slice_lines(path, "", start_line, _end_line),
    do: {:error, {:line_out_of_range, path, start_line, 0}}

  defp slice_lines(path, text, start_line, end_line) do
    from = start_line || 1

    case find_line_start(text, from, 1, 0) do
      {:ok, start_byte} ->
        end_byte = find_line_end(text, end_line, from, start_byte)
        {:ok, binary_part(text, start_byte, end_byte - start_byte)}

      {:error, total} ->
        {:error, {:line_out_of_range, path, from, total}}
    end
  end

  defp find_line_start(text, target, target, offset) when offset < byte_size(text),
    do: {:ok, offset}

  defp find_line_start(text, target, cur, offset) when offset < byte_size(text) do
    case :binary.match(text, "\n", scope: {offset, byte_size(text) - offset}) do
      {nl_pos, 1} -> find_line_start(text, target, cur + 1, nl_pos + 1)
      :nomatch -> {:error, cur}
    end
  end

  defp find_line_start(_text, _target, cur, _offset), do: {:error, cur - 1}

  defp find_line_end(text, nil, _cur, _offset), do: byte_size(text)

  defp find_line_end(text, target, cur, offset) do
    size = byte_size(text)

    case :binary.match(text, "\n", scope: {offset, size - offset}) do
      :nomatch -> size
      {nl_pos, 1} when cur == target -> nl_pos + 1
      {nl_pos, 1} when nl_pos + 1 == size -> size
      {nl_pos, 1} -> find_line_end(text, target, cur + 1, nl_pos + 1)
    end
  end

  defp cap_slice(path, slice, max_bytes) do
    slice_size = byte_size(slice)

    if slice_size <= max_bytes do
      {:ok, result(slice, slice_size, false)}
    else
      text(path, binary_part(slice, 0, max_bytes), slice_size, max_bytes)
    end
  end

  defp read_image(env, path, mime_type, size, context) do
    max_bytes = Context.opt(context, :max_image_bytes, @default_max_image_bytes)

    cond do
      context.caller == :codemode -> {:error, {:image_for_script, path}}
      not takes_images?(context) -> {:error, {:image_for_text_model, path}}
      size > max_bytes -> {:error, {:image_too_large, path, size, max_bytes}}
      true -> read_image(env, path, mime_type, size)
    end
  end

  defp read_image(env, path, mime_type, size) do
    with {:ok, data} <- FS.read(env, path),
         {:ok, {width, height}} <- dimensions(path, mime_type, data),
         :ok <- within_side(path, width, height) do
      {:ok,
       %{
         path: path,
         image: Pea.Content.image(data, mime_type),
         width: width,
         height: height,
         size: size
       }}
    end
  end

  defp dimensions(path, mime_type, data) do
    case Image.dimensions(data) do
      {:ok, dimensions} -> {:ok, dimensions}
      :error -> {:error, {:bad_image, path, mime_type}}
    end
  end

  defp within_side(path, width, height) do
    if max(width, height) > @max_image_side,
      do: {:error, {:image_too_wide, path, width, height}},
      else: :ok
  end

  defp takes_images?(%Context{session_opts: opts}) do
    case Keyword.get(opts, :model) do
      %Pea.Model{} = model -> Pea.Model.input?(model, :image)
      nil -> true
    end
  end

  defp max_bytes(%Context{caller: :codemode} = context),
    do: Context.opt(context, :codemode_max_bytes, @default_codemode_max_bytes)

  defp max_bytes(context), do: Context.opt(context, :max_bytes, @default_max_bytes)

  defp render(%{image: image} = read, _caller) do
    %{path: path, width: width, height: height, size: size} = read
    note = "Image file #{path} (#{image.mime_type}, #{width}x#{height}, #{format_size(size)})"

    [Pea.Content.text(note), image]
  end

  defp render(%{content: content, size: size, truncated?: truncated?}, :codemode) do
    %{"content" => content, "size" => size, "truncated" => truncated?}
  end

  defp render(%{content: content, truncated?: false}, :model), do: content

  defp render(%{content: content, size: size}, :model) do
    content <> Pea.Tool.truncation_note(byte_size(content), size)
  end

  defp read(env, path, size, max_bytes) do
    with {:ok, bytes} <- FS.read(env, path, max_bytes) do
      text(path, bytes, size, max_bytes)
    end
  end

  defp text(path, bytes, size, max_bytes) do
    truncated? = size > max_bytes

    case :unicode.characters_to_binary(bytes) do
      content when is_binary(content) -> {:ok, result(content, size, truncated?)}
      {:incomplete, "", _partial} when truncated? -> {:error, {:cap_too_small, path, max_bytes}}
      {:incomplete, content, _partial} when truncated? -> {:ok, result(content, size, true)}
      _ -> {:error, {:binary_file, path, size}}
    end
  end

  defp result(content, size, truncated?) do
    %{content: content, size: size, truncated?: truncated?}
  end

  defp describe({:invalid_line, name, value}) do
    "#{name} must be a positive integer, got #{value}"
  end

  defp describe({:invalid_range, start_line, end_line}) do
    "start_line (#{start_line}) must be <= end_line (#{end_line})"
  end

  defp describe({:range_on_image, path}) do
    "#{path} is an image; start_line and end_line apply only to text files"
  end

  defp describe({:range_file_too_large, path, size, max_bytes}) do
    "#{path} is #{size} bytes, over the #{max_bytes}-byte limit for line-range reads"
  end

  defp describe({:line_out_of_range, path, start_line, total}) do
    "#{path} has #{total} lines, so start_line #{start_line} is past the end"
  end

  defp describe({:cap_too_small, path, max_bytes}) do
    "#{path}: the first character does not fit in the #{max_bytes}-byte read limit"
  end

  defp describe({:image_for_script, path}),
    do: "#{path} is an image, and scripts can't receive images"

  defp describe({:image_for_text_model, path}),
    do: "#{path} is an image, and the session's model doesn't take images"

  defp describe({:image_too_large, path, size, max_bytes}),
    do: "#{path} is a #{size}-byte image, over the #{max_bytes}-byte image limit"

  defp describe({:image_too_wide, path, width, height}),
    do: "#{path} is #{width}x#{height} pixels, over the #{@max_image_side}-pixel limit per side"

  defp describe({:bad_image, path, mime_type}),
    do: "#{path} starts like #{mime_type}, but its header can't be read"

  defp describe(reason), do: FS.describe(reason)

  defp format_size(bytes) when bytes < 1024, do: "#{bytes} bytes"
  defp format_size(bytes) when bytes < 1_048_576, do: "#{round(bytes / 1024)} KB"
  defp format_size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"
end
