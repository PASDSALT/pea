defmodule Pea.Env.Local do
  @moduledoc """
  Runs a session's commands and file operations on the host, with no isolation.

  Commands run as `bash -c` ports in the given directory, through `Pea.Env.Port`.
  They see the BEAM's environment variables. Files are read and written with `File`.

      {:ok, env} = Pea.Env.start(Pea.Env.Local, root: "/app", session_id: "s1")
      {:ok, ref, _handle} = Pea.Env.run(env, "echo hi")
      # receives {:pea_env, ref, {:data, "hi\\n"}}, then {:pea_env, ref, {:exit, 0}}

  ## Options

    * `:root` - the workspace directory. Required. `Pea.Env.start/2` passes the
      session's root.

  `env/1` builds a local env without starting it, for a root that may not exist yet.

      Pea.Env.Local.env("/app")
      #=> {Pea.Env.Local, state}

  ## Commands

  The command stops when the process that called `Pea.Env.run/3` exits.
  `Pea.Env.kill/2` kills the command's process group.

  `Pea.Env.stop/1` returns `:ok`. Commands still running stop with their callers.

  ## Files

  `Pea.Env.write/3` writes a temp file beside the target and renames it into place.
  It keeps an existing file's mode. A symlink at the path is replaced by a file.
  """

  @behaviour Pea.Env

  import Bitwise, only: [&&&: 2]

  @temp_bytes 8

  @typedoc "The local env state."
  @type state :: %{root: Path.t()}

  @impl Pea.Env
  @spec start(keyword()) :: {:ok, state()} | {:error, String.t()}
  def start(opts) do
    root = Keyword.fetch!(opts, :root)

    if File.dir?(root),
      do: {:ok, state(root)},
      else: {:error, "#{root} is not a directory"}
  end

  @doc """
  Builds a local env rooted at `root` without checking that the directory exists.

  A command run in a missing directory returns `{:error, reason}` from
  `Pea.Env.run/3`.

  ## Examples

      iex> {Pea.Env.Local, _state} = env = Pea.Env.Local.env("/app/lib/..")
      iex> Pea.Env.root(env)
      "/app"
  """
  @spec env(Path.t()) :: Pea.Env.t()
  def env(root) when is_binary(root), do: {__MODULE__, state(root)}

  defp state(root), do: %{root: Path.expand(root)}

  @impl Pea.Env
  @spec run(state(), String.t(), Path.t()) ::
          {:ok, reference(), Pea.Env.Port.handle()} | {:error, String.t()}
  def run(_state, command, cwd) do
    cond do
      not File.dir?(cwd) ->
        {:error, "#{cwd} is not a directory, so no command can be run there"}

      bash = System.find_executable("bash") ->
        Pea.Env.Port.run(bash, ["-c", "exec 0</dev/null; " <> command], cd: cwd)

      true ->
        {:error, "bash is not on the PATH, so no command can be run"}
    end
  end

  @impl Pea.Env
  @spec kill(state(), Pea.Env.Port.handle()) :: :ok
  def kill(_state, handle), do: Pea.Env.Port.kill(handle)

  @impl Pea.Env
  @spec handoff(state(), Pea.Env.Port.handle(), pid()) :: :ok
  def handoff(_state, handle, pid), do: Pea.Env.Port.handoff(handle, pid)

  @impl Pea.Env
  @spec read(state(), Path.t(), pos_integer() | :all) ::
          {:ok, binary()} | {:error, File.posix()}
  def read(_state, path, :all), do: File.read(path)

  def read(_state, path, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, max_bytes)) do
      {:ok, {:ok, bytes}} -> {:ok, bytes}
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl Pea.Env
  @spec write(state(), Path.t(), iodata()) ::
          {:ok, :created | :replaced} | {:error, File.posix()}
  def write(_state, path, contents) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, result, mode} <- target(path) do
      replace(path, contents, result, mode)
    end
  end

  @impl Pea.Env
  @spec append(state(), Path.t(), iodata()) :: :ok | {:error, File.posix()}
  def append(_state, path, contents) do
    with :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, contents, [:append])
    end
  end

  @impl Pea.Env
  @spec stat(state(), Path.t()) :: {:ok, Pea.Env.stat()} | {:error, File.posix()}
  def stat(_state, path) do
    with {:ok, %File.Stat{type: type, size: size}} <- File.stat(path) do
      {:ok, %{type: type(type), size: size}}
    end
  end

  @impl Pea.Env
  @spec root(state()) :: Path.t()
  def root(state), do: state.root

  @impl Pea.Env
  @spec stop(state()) :: :ok
  def stop(_state), do: :ok

  defp type(type) when type in [:regular, :directory], do: type
  defp type(_type), do: :other

  # Follow symlinks for the mode and replace them via `File.rename/2`.
  defp target(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      # Keep permission bits for chmod.
      {:ok, %File.Stat{mode: mode}} -> {:ok, :replaced, mode &&& 0o7777}
      {:error, :enoent} -> {:ok, :created, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp replace(path, contents, result, mode) do
    tmp = temp_path(path)

    with :ok <- write_temp(tmp, contents, mode),
         :ok <- File.rename(tmp, path) do
      {:ok, result}
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, reason}
    end
  end

  defp write_temp(tmp, contents, mode) do
    case File.open(tmp, [:write, :binary, :raw], &sync(&1, contents)) do
      {:ok, :ok} -> chmod(tmp, mode)
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync(fd, contents) do
    with :ok <- :file.write(fd, contents), do: :file.sync(fd)
  end

  defp chmod(_tmp, nil), do: :ok
  defp chmod(tmp, mode), do: File.chmod(tmp, mode)

  defp temp_path(path) do
    suffix = @temp_bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    Path.join(Path.dirname(path), ".pea-" <> suffix <> ".tmp")
  end
end
