defmodule Pea.Tool.Write do
  @moduledoc """
  Writes a file in the session's env, creating it or replacing its contents.

  `"path"` is resolved against `context.root` with `Pea.Tool.FS.resolve/2`.
  Missing parent directories are created.

      context = Pea.Tool.Context.new(root: "/app")

      Pea.Tool.Write.execute(
        %{"path" => "lib/new.ex", "content" => "defmodule New do\\nend\\n"},
        context
      )
      #=> {:ok, "write: created /app/lib/new.ex (21 bytes)"}

      Pea.Tool.Write.execute(%{"path" => "lib/new.ex", "content" => ""}, context)
      #=> {:ok, "write: replaced /app/lib/new.ex (0 bytes)"}

      Pea.Tool.Write.execute(%{"path" => "no/dir/a.ex", "content" => "x"}, context)
      #=> {:ok, "write: created /app/no/dir/a.ex (1 bytes)"}
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Tool.Context
  alias Pea.Tool.FS

  @name "write"

  @description """
  Write a file, creating it or replacing its entire contents.

  The path may be absolute, or relative to the session's root directory. Missing
  parent directories are created. The reply says whether the file was created or
  replaced. To change part of a file, use `edit` instead — it does not need the
  whole file restated, and it fails loudly if the text it is looking for has
  moved.
  """

  @impl Pea.Tool
  def spec(_opts) do
    ToolDecl.new(@name, String.trim(@description), %{
      "type" => "object",
      "properties" => %{
        "path" => FS.path_property(),
        "content" => %{
          "type" => "string",
          "description" => "The file's complete new contents. May be empty."
        }
      },
      "required" => ["path", "content"]
    })
  end

  @doc """
  Returns `:sequential`.
  """
  @impl Pea.Tool
  def execution_mode, do: :sequential

  @impl Pea.Tool
  def options, do: []

  @doc """
  Writes `"content"` to `"path"`.

  Returns `{:ok, message}` reporting whether the file was created or replaced
  and its byte size, or `{:error, message}` if the write fails.
  """
  @impl Pea.Tool
  def execute(%{"path" => path, "content" => content}, %Context{} = context) do
    path = FS.resolve(path, context)

    case FS.write(Context.env(context), path, content) do
      {:ok, result} -> {:ok, "#{@name}: #{result} #{path} (#{byte_size(content)} bytes)"}
      {:error, reason} -> {:error, "#{@name}: " <> FS.describe(reason)}
    end
  end
end
