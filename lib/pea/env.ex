defmodule Pea.Env do
  @moduledoc """
  Behaviour and dispatch functions for running commands and file operations in
  a session's environment.

  An env is where a session's tools run and lives for the duration of the
  session. Files in `/tmp`, background processes started with `&`, and installed
  packages persist until the session stops.

  An env handle is a `{module, state}` tuple where `module` implements `Pea.Env`
  and `state` is the term returned by `c:start/1`.

      {:ok, env} = Pea.Env.start(Pea.Env.Local, root: "/app", session_id: "s1")

      {:ok, ref, handle} = Pea.Env.run(env, "mix test")

      receive do
        {:pea_env, ^ref, {:data, bytes}} -> bytes      # stdout and stderr, merged
        {:pea_env, ^ref, {:exit, status}} -> status    # an integer, or :killed
      end

      :ok = Pea.Env.kill(env, handle)
      {:ok, :created} = Pea.Env.write(env, "notes/plan.md", "# Plan")
      {:ok, "# Plan"} = Pea.Env.read(env, "notes/plan.md")

      :ok = Pea.Env.stop(env)

  ## Spec

  A spec is `module` or `{module, opts}`. `start/2` pops `:setup` from `opts`
  and passes the remaining options to `c:start/1`, merged with `:root` and
  `:session_id` from `base`.

  ## Setup

  `:setup` is a bash command. `start/2` runs it once in `root/1` after the
  driver starts. A non-zero exit stops the env and returns `{:error, reason}`.

      Pea.Env.start({Pea.Env.Local, setup: "mix deps.get"}, root: "/app", session_id: "s1")
      #=> {:ok, {Pea.Env.Local, state}}
      #=> {:error, "setup exited 1: ..."}

  ## Commands

  `run/3` starts a bash command and streams its output to the caller. Stderr is
  merged into stdout, and `{:exit, status}` is sent last. A command finishes
  when its shell exits, even if child processes it started are still running.

      {:pea_env, ref, {:data, bytes}}    # bytes: binary()
      {:pea_env, ref, {:exit, status}}   # status: non_neg_integer() | :killed

  `kill/2` kills a command and its process group, after which the caller
  receives `{:pea_env, ref, {:exit, :killed}}`. Processes started under `setsid`
  continue running until `stop/1`.

  `handoff/3` redirects a running command's subsequent messages to another
  process. Optional callback; `handoff?/1` returns whether the driver implements
  it.

      :ok = Pea.Env.handoff(env, handle, task_pid)
      # task_pid receives {:pea_env, ref, ...} messages sent after handoff/3 returns

  ## Files

  `read/3`, `write/3`, `append/3`, and `stat/2` operate on paths inside the env.
  Relative paths are expanded against `root/1`. `write/3` and `append/3` create
  missing parent directories. Errors are returned as `{:error, posix}` tuples.

      :ok = Pea.Env.append(env, "/tmp/pea/build.log", "compiling\n")

  ## Drivers

    * `Pea.Env.Local` - runs directly on the host without isolation.

  Drivers that spawn host processes can use `Pea.Env.Port`, and can be verified
  with `Pea.Env.ConformanceTest`. See [Environments](environments.md),
  [How to run a session in an env](how-to-run-a-session-in-an-env.md), and
  [How to write an env driver](how-to-write-an-env-driver.md).
  """

  @typedoc "Driver state for one session, such as a holder process, pod name, or VM handle."
  @type state :: term()

  @typedoc "A driver module and its state."
  @type t :: {module(), state()}

  @typedoc "A driver module, or a driver module and its options."
  @type spec :: module() | {module(), keyword()}

  @typedoc "Driver reference to a running command, passed to `c:kill/2` and `c:handoff/3`."
  @type handle :: term()

  @typedoc "Command exit status, or `:killed`."
  @type status :: non_neg_integer() | :killed

  @typedoc "File metadata returned by `stat/2`."
  @type stat :: %{type: :regular | :directory | :other, size: non_neg_integer()}

  @doc """
  Starts the env for one session.

  `opts` contains the driver's options merged with `:root` and `:session_id`.
  Returns `{:error, reason}` when the env cannot start.
  """
  @callback start(opts :: keyword()) :: {:ok, state()} | {:error, String.t()}

  @doc """
  Starts `command` with bash in `cwd`.

  Sends `{:pea_env, ref, {:data, bytes}}` chunks and a final
  `{:pea_env, ref, {:exit, status}}` message to the calling process. Returns
  `{:ok, ref, handle}`. The command's stdin is `/dev/null`.
  """
  @callback run(state(), command :: String.t(), cwd :: Path.t()) ::
              {:ok, reference(), handle()} | {:error, String.t()}

  @doc """
  Kills a running command and its process group.

  Returns `:ok` once the signal is sent, or if the command has already exited.
  """
  @callback kill(state(), handle()) :: :ok

  @doc """
  Redirects a running command's subsequent messages to `pid`.

  Messages sent before `c:handoff/3` returns remain in the previous owner's
  mailbox. Returns `:ok` if the command has already exited.
  """
  @callback handoff(state(), handle(), pid()) :: :ok

  @optional_callbacks handoff: 3

  @doc """
  Reads up to `max_bytes` from `path`, or the entire file when `max_bytes` is `:all`.

  `path` is absolute.
  """
  @callback read(state(), path :: Path.t(), max_bytes :: pos_integer() | :all) ::
              {:ok, binary()} | {:error, File.posix()}

  @doc """
  Writes `contents` to `path`, creating missing parent directories.

  `path` is absolute. Returns `{:ok, :created}` or `{:ok, :replaced}`.
  """
  @callback write(state(), path :: Path.t(), contents :: iodata()) ::
              {:ok, :created | :replaced} | {:error, File.posix()}

  @doc """
  Appends `contents` to `path`, creating the file and missing parent directories.

  `path` is absolute.
  """
  @callback append(state(), path :: Path.t(), contents :: iodata()) ::
              :ok | {:error, File.posix()}

  @doc """
  Returns the type and size of `path`.

  `path` is absolute.
  """
  @callback stat(state(), path :: Path.t()) :: {:ok, stat()} | {:error, File.posix()}

  @doc """
  Returns the workspace root directory inside the env.
  """
  @callback root(state()) :: Path.t()

  @doc """
  Kills running commands and cleans up resources created by `c:start/1`.
  """
  @callback stop(state()) :: :ok

  @doc """
  Starts an env from `spec` for one session.

  Merges `base` (`:root` and `:session_id`) with the options in `spec` and calls
  `c:start/1`. If `spec` includes `:setup`, runs that command in `root/1` before
  returning; stops the env and returns `{:error, reason}` if `:setup` exits
  non-zero.

  ## Examples

      Pea.Env.start({Pea.Env.Local, setup: "mix deps.get"}, root: "/app", session_id: "s1")
      #=> {:ok, {Pea.Env.Local, state}}
  """
  @spec start(spec(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def start(spec, base) when is_list(base) do
    {module, opts} = split(spec)
    {setup, opts} = Keyword.pop(opts, :setup)

    with {:ok, state} <- module.start(Keyword.merge(base, opts)) do
      env = {module, state}

      case setup(env, setup) do
        :ok ->
          {:ok, env}

        {:error, text} ->
          stop(env)
          {:error, text}
      end
    end
  end

  @doc """
  Runs `command` in `cwd` (defaults to `root/1`).

  See `c:run/3`.
  """
  @spec run(t(), String.t(), Path.t() | nil) ::
          {:ok, reference(), handle()} | {:error, String.t()}
  def run({module, state} = env, command, cwd \\ nil) when is_binary(command),
    do: module.run(state, command, path(env, cwd || "."))

  @doc """
  Kills a running command and its process group.

  See `c:kill/2`.
  """
  @spec kill(t(), handle()) :: :ok
  def kill({module, state}, handle), do: module.kill(state, handle)

  @doc """
  Redirects a running command's subsequent messages to `pid`.

  Returns `{:error, :unsupported}` when the driver does not implement
  `c:handoff/3`. See `c:handoff/3`.
  """
  @spec handoff(t(), handle(), pid()) :: :ok | {:error, :unsupported}
  def handoff({module, state} = env, handle, pid) when is_pid(pid) do
    if handoff?(env), do: module.handoff(state, handle, pid), else: {:error, :unsupported}
  end

  @doc """
  Returns whether the driver implements `c:handoff/3`.
  """
  @spec handoff?(t()) :: boolean()
  def handoff?({module, _state}) do
    Code.ensure_loaded?(module) and function_exported?(module, :handoff, 3)
  end

  @doc """
  Reads up to `max_bytes` from `path` (defaults to `:all`).

  See `c:read/3`.
  """
  @spec read(t(), Path.t(), pos_integer() | :all) :: {:ok, binary()} | {:error, File.posix()}
  def read({module, state} = env, path, max_bytes \\ :all) when is_binary(path),
    do: module.read(state, path(env, path), max_bytes)

  @doc """
  Writes `contents` to `path`.

  See `c:write/3`.
  """
  @spec write(t(), Path.t(), iodata()) :: {:ok, :created | :replaced} | {:error, File.posix()}
  def write({module, state} = env, path, contents) when is_binary(path),
    do: module.write(state, path(env, path), contents)

  @doc """
  Appends `contents` to `path`.

  See `c:append/3`.
  """
  @spec append(t(), Path.t(), iodata()) :: :ok | {:error, File.posix()}
  def append({module, state} = env, path, contents) when is_binary(path),
    do: module.append(state, path(env, path), contents)

  @doc """
  Returns the type and size of `path`.

  See `c:stat/2`.
  """
  @spec stat(t(), Path.t()) :: {:ok, stat()} | {:error, File.posix()}
  def stat({module, state} = env, path) when is_binary(path),
    do: module.stat(state, path(env, path))

  @doc """
  Returns the env's workspace root directory.

  See `c:root/1`.
  """
  @spec root(t()) :: Path.t()
  def root({module, state}), do: module.root(state)

  @doc """
  Kills running commands and cleans up resources created by `c:start/1`.

  See `c:stop/1`.
  """
  @spec stop(t()) :: :ok
  def stop({module, state}), do: module.stop(state)

  defp split({module, opts}) when is_atom(module) and is_list(opts), do: {module, opts}
  defp split(module) when is_atom(module), do: {module, []}

  defp path(env, path), do: Path.expand(path, root(env))

  defp setup(_env, nil), do: :ok

  defp setup(env, command) when is_binary(command) do
    case run(env, command) do
      {:ok, ref, _handle} -> await_setup(ref, [])
      {:error, text} -> {:error, "setup did not start: " <> text}
    end
  end

  defp await_setup(ref, acc) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} -> await_setup(ref, [acc, bytes])
      {:pea_env, ^ref, {:exit, 0}} -> :ok
      {:pea_env, ^ref, {:exit, status}} -> {:error, "setup exited #{status}: #{output(acc)}"}
    end
  end

  defp output(acc), do: acc |> IO.iodata_to_binary() |> String.trim()
end
