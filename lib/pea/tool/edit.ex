defmodule Pea.Tool.Edit do
  @name "edit"

  @default_max_bytes 1_048_576

  @options [
    max_bytes: [
      type: :pos_integer,
      default: @default_max_bytes,
      doc: "Maximum file size in bytes. Files larger than `:max_bytes` are refused."
    ]
  ]

  @moduledoc """
  Replaces a single exact occurrence of `"old_string"` in a file with `"new_string"`.

  `"path"` is resolved against `context.root` with `Pea.Tool.FS.resolve/2` and
  read and written in the session's env. `"old_string"` must appear in the file
  exactly once (including overlapping matches), matched byte-for-byte including
  whitespace and line endings. An empty `"new_string"` deletes the matched text.

      context = Pea.Tool.Context.new(root: "/app")

      Pea.Tool.Edit.execute(
        %{"path" => "lib/a.ex", "old_string" => "def run(x)", "new_string" => "def run(x, y)"},
        context
      )
      #=> {:ok, "edit: replaced 1 occurrence in /app/lib/a.ex at line 3 (212 bytes)"}

  A string found more than once is refused with the occurrence count:

      Pea.Tool.Edit.execute(
        %{"path" => "lib/a.ex", "old_string" => "end", "new_string" => ""},
        context
      )
      #=> {:error, "edit: the text in \\"old_string\\" appears 4 times in /app/lib/a.ex; include enough surrounding lines to name just one"}

  ## Options

  #{NimbleOptions.docs(@options)}
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Tool.Context
  alias Pea.Tool.FS

  @description """
  Replace an exact stretch of text in a file.

  `old_string` must appear in the file exactly once, or nothing is changed: if it
  appears more than once, the reply says how many times, and the fix is to include
  more of the surrounding lines until the text is unique. The match is exact,
  including whitespace and indentation, so copy the text from a `read` of the file
  rather than retyping it. An empty `new_string` deletes the text.
  """

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(@name, String.trim(@description), %{
      "type" => "object",
      "properties" => %{
        "path" => FS.path_property(),
        "old_string" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "The exact text to replace. Must occur exactly once in the file."
        },
        "new_string" => %{
          "type" => "string",
          "description" => "The text to put in its place. Empty deletes the old text."
        }
      },
      "required" => ["path", "old_string", "new_string"]
    })
  end

  @doc """
  Returns `:sequential`.
  """
  @impl Pea.Tool
  def execution_mode, do: :sequential

  @impl Pea.Tool
  def options, do: @options

  @doc """
  Replaces `"old_string"` with `"new_string"` in `"path"`.

  Returns `{:ok, message}` with the 1-based starting line of the match and the
  updated file's byte size. Returns `{:error, message}` when `"old_string"` is
  not found, appears more than once, or equals `"new_string"`, or when the file
  exceeds `:max_bytes`, is binary, or cannot be read or written.
  """
  @impl Pea.Tool
  def execute(
        %{"path" => path, "old_string" => old, "new_string" => new},
        %Context{} = context
      ) do
    path = FS.resolve(path, context)

    case edit(path, old, new, context) do
      {:ok, %{line: line, bytes: bytes}} ->
        {:ok, "#{@name}: replaced 1 occurrence in #{path} at line #{line} (#{bytes} bytes)"}

      {:error, reason} ->
        {:error, "#{@name}: " <> describe(reason)}
    end
  end

  defp edit(path, old, new, context) when is_binary(path) do
    max_bytes = Context.opt(context, :max_bytes, @default_max_bytes)
    env = Context.env(context)

    with :ok <- changed(path, old, new),
         {:ok, content} <- read(env, path, max_bytes),
         {:ok, offset} <- locate(path, content, old) do
      replace(env, path, content, offset, old, new)
    end
  end

  defp changed(path, old, new) do
    if old == new, do: {:error, {:no_change, path}}, else: :ok
  end

  defp read(env, path, max_bytes) do
    with {:ok, %{size: size}} <- FS.stat(env, path) do
      if size > max_bytes,
        do: {:error, {:too_large, path, size, max_bytes}},
        else: text(env, path)
    end
  end

  defp text(env, path) do
    with {:ok, content} <- FS.read(env, path) do
      if String.valid?(content),
        do: {:ok, content},
        else: {:error, {:binary_file, path, byte_size(content)}}
    end
  end

  defp locate(path, content, old) do
    case offsets(content, old) do
      {0, _first} -> {:error, {:not_found, path}}
      {1, first} -> {:ok, first}
      {count, _first} -> {:error, {:not_unique, path, count}}
    end
  end

  defp offsets(content, pattern) do
    offsets(content, :binary.compile_pattern(pattern), 0, 0, nil)
  end

  defp offsets(content, pattern, from, count, first) do
    case :binary.match(content, pattern, scope: {from, byte_size(content) - from}) do
      {offset, _length} -> offsets(content, pattern, offset + 1, count + 1, first || offset)
      :nomatch -> {count, first}
    end
  end

  defp replace(env, path, content, offset, old, new) do
    size = byte_size(old)
    prefix = binary_part(content, 0, offset)
    suffix = binary_part(content, offset + size, byte_size(content) - offset - size)
    updated = [prefix, new, suffix]

    with {:ok, _result} <- FS.write(env, path, updated) do
      {:ok, %{line: line(prefix), bytes: IO.iodata_length(updated)}}
    end
  end

  defp line(""), do: 1
  defp line(prefix), do: 1 + length(:binary.matches(prefix, "\n"))

  defp describe({:no_change, path}) do
    ~s("old_string" and "new_string" are identical, so there is nothing to change in #{path})
  end

  defp describe({:not_found, path}) do
    ~s(#{path} does not contain the text in "old_string" — it may differ in whitespace, ) <>
      "indentation or line endings, or the file may have changed since it was read"
  end

  defp describe({:not_unique, path, count}) do
    ~s(the text in "old_string" appears #{count} times in #{path}; ) <>
      "include enough surrounding lines to name just one"
  end

  defp describe({:too_large, path, size, max_bytes}) do
    "#{path} is #{size} bytes, over the #{max_bytes}-byte limit for one edit"
  end

  defp describe(reason), do: FS.describe(reason)
end
