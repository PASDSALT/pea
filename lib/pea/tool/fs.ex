defmodule Pea.Tool.FS do
  @moduledoc """
  Filesystem helpers shared by `Pea.Tool.Read`, `Pea.Tool.Write`, and `Pea.Tool.Edit`.

  `stat/2`, `read/3`, and `write/3` operate on a `t:Pea.Env.t/0` and wrap
  errors as `t:reason/0` tuples for `describe/1`.

      env = Pea.Tool.Context.env(context)

      Pea.Tool.FS.write(env, "/app/lib/a.ex", "defmodule A do\\nend\\n")
      #=> {:ok, :created}

      Pea.Tool.FS.write(env, "/app/lib/a.ex", ["defmodule A do\\n", "end\\n"])
      #=> {:ok, :replaced}

      Pea.Tool.FS.read(env, "/app/lib/a.ex", 9)
      #=> {:ok, "defmodule"}
  """

  alias Pea.Env

  @typedoc """
  File operation error reason formatted by `describe/1`.
  """
  @type reason ::
          {:not_a_file, Path.t(), atom()}
          | {:binary_file, Path.t(), non_neg_integer()}
          | {:unreadable, Path.t(), File.posix()}
          | {:unwritable, Path.t(), File.posix()}

  @doc """
  Returns the JSON Schema property every file tool declares for `"path"`.

  ## Examples

      iex> Pea.Tool.FS.path_property()
      %{
        "type" => "string",
        "minLength" => 1,
        "description" => "Absolute path, or a path relative to the session root."
      }
  """
  @spec path_property() :: %{String.t() => String.t() | pos_integer()}
  def path_property do
    %{
      "type" => "string",
      "minLength" => 1,
      "description" => "Absolute path, or a path relative to the session root."
    }
  end

  @doc """
  Expands `path` relative to `context.root`.

  ## Examples

      iex> context = Pea.Tool.Context.new(root: "/app")
      iex> Pea.Tool.FS.resolve("lib/a.ex", context)
      "/app/lib/a.ex"
  """
  @spec resolve(Path.t(), Pea.Tool.Context.t()) :: Path.t()
  def resolve(path, %Pea.Tool.Context{root: root}) when is_binary(path),
    do: Path.expand(path, root)

  @doc """
  Returns `{:ok, %{size: size}}` for the regular file at `path` in `env`.

  Returns `{:error, {:not_a_file, path, type}}` for a directory or another kind
  of file, and `{:error, {:unreadable, path, posix}}` when the stat fails.

  ## Examples

      iex> env = Pea.Env.Local.env("/")
      iex> Pea.Tool.FS.stat(env, "/no/such/file")
      {:error, {:unreadable, "/no/such/file", :enoent}}

      iex> Pea.Tool.FS.stat(Pea.Env.Local.env("/"), "/")
      {:error, {:not_a_file, "/", :directory}}
  """
  @spec stat(Env.t(), Path.t()) :: {:ok, %{size: non_neg_integer()}} | {:error, reason()}
  def stat(env, path) when is_binary(path) do
    case Env.stat(env, path) do
      {:ok, %{type: :regular, size: size}} -> {:ok, %{size: size}}
      {:ok, %{type: type}} -> {:error, {:not_a_file, path, type}}
      {:error, reason} -> {:error, {:unreadable, path, reason}}
    end
  end

  @doc """
  Reads up to `max_bytes` (defaults to `:all`) from `path` in `env`.

  Returns `{:error, {:unreadable, path, posix}}` when the read fails.
  """
  @spec read(Env.t(), Path.t(), pos_integer() | :all) :: {:ok, binary()} | {:error, reason()}
  def read(env, path, max_bytes \\ :all) when is_binary(path) do
    case Env.read(env, path, max_bytes) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, {:unreadable, path, reason}}
    end
  end

  @doc """
  Replaces the contents of `path` in `env`.

  Returns `{:ok, :created}` when the file did not exist and `{:ok, :replaced}` when
  it did. `contents` may be iodata. Missing parent directories are created.

  A directory at `path` returns `{:error, {:not_a_file, path, :directory}}`. A write
  that fails returns `{:error, {:unwritable, path, posix}}`.
  """
  @spec write(Env.t(), Path.t(), iodata()) :: {:ok, :created | :replaced} | {:error, reason()}
  def write(env, path, contents) when is_binary(path) do
    case Env.write(env, path, contents) do
      {:ok, result} -> {:ok, result}
      {:error, :eisdir} -> {:error, {:not_a_file, path, :directory}}
      {:error, reason} -> {:error, {:unwritable, path, reason}}
    end
  end

  @doc """
  Formats a `t:reason/0` as an error message.

  ## Examples

      iex> Pea.Tool.FS.describe({:not_a_file, "/app/lib", :directory})
      "/app/lib is a directory, not a regular file"

      iex> Pea.Tool.FS.describe({:unreadable, "/app/nope.ex", :enoent})
      "/app/nope.ex: no such file or directory"
  """
  @spec describe(reason()) :: String.t()
  def describe({:not_a_file, path, :other}), do: "#{path} is not a regular file"
  def describe({:not_a_file, path, type}), do: "#{path} is a #{type}, not a regular file"

  def describe({:binary_file, path, size}) do
    "#{path} is #{size} bytes of binary data, not text"
  end

  def describe({:unreadable, path, reason}), do: "#{path}: #{posix(reason)}"
  def describe({:unwritable, path, reason}), do: "#{path} could not be written: #{posix(reason)}"

  defp posix(reason), do: reason |> :file.format_error() |> List.to_string()
end
