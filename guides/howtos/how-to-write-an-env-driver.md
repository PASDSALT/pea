# How to write an env driver

This guide shows how to implement the `Pea.Env` behaviour for a custom execution
environment (such as a Linux namespace sandbox, container pod, or remote VM),
use `Pea.Env.Port` when commands run as local OS processes, and verify your
driver with `Pea.Env.ConformanceTest`. To configure a session to use an
environment, see [How to run a session in an env](how-to-run-a-session-in-an-env.md).

## Implement the Pea.Env callbacks

An environment is a `{module, state}` tuple (`t:Pea.Env.t/0`) where `module`
implements `Pea.Env` and `state` is the term returned by `c:Pea.Env.start/1`.
Create a module that declares `@behaviour Pea.Env` and implements
`c:Pea.Env.start/1`, `c:Pea.Env.run/3`, `c:Pea.Env.kill/2`, `c:Pea.Env.read/3`,
`c:Pea.Env.write/3`, `c:Pea.Env.append/3`, `c:Pea.Env.stat/2`,
`c:Pea.Env.root/1`, `c:Pea.Env.stop/1`, and optionally `c:Pea.Env.handoff/3`.

The example below implements a driver that clears the BEAM's OS environment
variables, gives each session its own isolated `/tmp` directory, and runs
commands via `Pea.Env.Port`:

```elixir
defmodule MyApp.Env.CleanHost do
  @behaviour Pea.Env

  alias Pea.Env.Local
  alias Pea.Env.Port

  @path "/usr/local/bin:/usr/bin:/bin"

  defstruct [:root, :tmp_dir, :env]

  @impl Pea.Env
  def start(opts) do
    root = opts |> Keyword.fetch!(:root) |> Path.expand()
    session_id = Keyword.get(opts, :session_id, "env")
    extra_env = Keyword.get(opts, :env, %{})

    tmp_dir =
      Path.join([
        System.tmp_dir!(),
        "clean-host-#{session_id}-#{System.unique_integer([:positive])}"
      ])

    cond do
      not File.dir?(root) ->
        {:error, "#{root} is not a directory"}

      match?({:error, _}, File.mkdir_p(tmp_dir)) ->
        {:error, "could not create #{tmp_dir}"}

      true ->
        env =
          %{"PATH" => @path, "HOME" => tmp_dir, "TMPDIR" => tmp_dir, "LANG" => "C.UTF-8"}
          |> Map.merge(extra_env)
          |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)

        {:ok, %__MODULE__{root: root, tmp_dir: tmp_dir, env: env}}
    end
  end

  @impl Pea.Env
  def run(%__MODULE__{} = state, command, cwd) do
    if File.dir?(cwd) do
      env_exe = System.find_executable("env") || "/usr/bin/env"
      args = ["-i" | state.env] ++ ["bash", "-c", "exec 0</dev/null; " <> command]
      Port.run(env_exe, args, cd: cwd)
    else
      {:error, "#{cwd} is not a directory"}
    end
  end

  @impl Pea.Env
  def kill(_state, handle), do: Port.kill(handle)

  @impl Pea.Env
  def handoff(_state, handle, pid), do: Port.handoff(handle, pid)

  @impl Pea.Env
  def read(state, path, max_bytes), do: Local.read(nil, map_path(state, path), max_bytes)

  @impl Pea.Env
  def write(state, path, contents), do: Local.write(nil, map_path(state, path), contents)

  @impl Pea.Env
  def append(state, path, contents), do: Local.append(nil, map_path(state, path), contents)

  @impl Pea.Env
  def stat(state, path), do: Local.stat(nil, map_path(state, path))

  @impl Pea.Env
  def root(%__MODULE__{root: root}), do: root

  @impl Pea.Env
  def stop(%__MODULE__{tmp_dir: tmp_dir}) do
    _ = File.rm_rf(tmp_dir)
    :ok
  end

  defp map_path(%__MODULE__{tmp_dir: tmp_dir}, "/tmp"), do: tmp_dir

  defp map_path(%__MODULE__{tmp_dir: tmp_dir}, "/tmp/" <> rest),
    do: Path.join(tmp_dir, rest)

  defp map_path(_state, path), do: path
end
```

Your driver must satisfy these contract requirements:

- **Startup and `:setup` (`c:Pea.Env.start/1`)** — `Pea.Env.start/2` pops
  `:setup` from the user's options, merges `:root` and `:session_id`, calls your
  `c:Pea.Env.start/1`, and then runs `:setup` (if present) via `Pea.Env.run/3`.
  If `:setup` exits non-zero, `Pea.Env.start/2` calls your `c:Pea.Env.stop/1`
  automatically.
- **Command execution (`c:Pea.Env.run/3`)** — Run `command` with `bash` in
  `cwd` (which `Pea.Env.run/3` expands against `c:Pea.Env.root/1` before calling
  your callback). Connect `stdin` to `/dev/null`, merge `stderr` into `stdout`
  in order, and send output chunks to the calling process as
  `{:pea_env, ref, {:data, bytes}}` followed by a terminal
  `{:pea_env, ref, {:exit, status}}` when the shell exits. Background processes
  started with `&` must outlive the command without holding its output stream
  open.
- **Killing a command (`c:Pea.Env.kill/2`)** — Kill both the command and its
  process group, and deliver `{:pea_env, ref, {:exit, :killed}}` to the caller.
  Processes started in a new session (`setsid`) may survive `c:Pea.Env.kill/2`
  until `c:Pea.Env.stop/1`. Calling `c:Pea.Env.kill/2` on a command that has
  already exited must return `:ok`.
- **Handing off a running command (`c:Pea.Env.handoff/3`)** — Implement the
  optional `c:Pea.Env.handoff/3` callback to redirect a running command's
  subsequent `{:pea_env, ref, ...}` messages to a new process `pid`. When a
  driver exports `handoff/3` (`Pea.Env.handoff?/1`), `Pea.Tool.Bash` promotes a
  foreground command that reaches its timeout into a `Pea.BackgroundTask.Bash`
  task instead of killing it.
- **File operations (`c:Pea.Env.read/3`, `c:Pea.Env.write/3`, `c:Pea.Env.append/3`, `c:Pea.Env.stat/2`)** —
  `Pea.Env` expands relative paths against `c:Pea.Env.root/1` before invoking
  your callbacks, so `path` is always absolute. `c:Pea.Env.write/3` and
  `c:Pea.Env.append/3` must create missing parent directories.
  `c:Pea.Env.write/3` returns `{:ok, :created}` when creating a new file or
  `{:ok, :replaced}` when overwriting an existing one. Return POSIX atoms
  (`:enoent`, `:eisdir`, `:eacces`, `:erofs`) on failure. Files written via
  file callbacks in the root or `/tmp` must be visible to commands in `run/3`,
  and vice versa.
- **Environment variables** — Isolating drivers should clear the BEAM's
  environment variables so secrets held by the host node are not exposed to
  shell commands.
- **Teardown (`c:Pea.Env.stop/1`)** — Stop any remaining processes (including
  background daemons) and remove all containers, VMs, or temporary directories
  created in `c:Pea.Env.start/1`.

Refer to `Pea.Env` for the complete callback and type specifications.

## Run local command ports with Pea.Env.Port

When a driver runs commands by spawning a local executable on the host (such as
`nsenter` into a Linux namespace holder or `podman exec` into a container),
delegate process management to `Pea.Env.Port`:

- `Pea.Env.Port.run/3` opens the executable in a dedicated process, merges
  `stderr` into `stdout`, monitors the caller, and sends `{:pea_env, ref, ...}`
  messages.
- `Pea.Env.Port.kill/1` terminates the command, drains the port, and sends
  `{:pea_env, ref, {:exit, :killed}}`.
- `Pea.Env.Port.handoff/2` transfers message delivery and caller monitoring to
  another process.

By default, `Pea.Env.Port.kill/1` calls `Pea.Shell.kill_group/1` to send
`SIGKILL` to the OS process group led by the port's executable. If the child
process tree lives inside a container or remote runtime where killing the local
client process is not enough, pass a custom `:kill` function to
`Pea.Env.Port.run/3`:

```elixir
Pea.Env.Port.run(
  podman_executable,
  ["exec", "-w", cwd, container_name, "setsid", "-w", "bash", "-c", inner_script],
  kill: fn _os_pid ->
    System.cmd(podman_executable, ["exec", container_name, "kill", "-KILL", "--", "-#{pgid}"])
    :ok
  end
)
```

## Verify the driver with ConformanceTest

Add `use Pea.Env.ConformanceTest` to an ExUnit test module to run the standard
conformance suite against your driver:

```elixir
defmodule MyApp.Env.CleanHostTest do
  use ExUnit.Case, async: true

  use Pea.Env.ConformanceTest,
    env: {MyApp.Env.CleanHost, []},
    isolated: true,
    leftovers: fn ->
      Path.wildcard(Path.join(System.tmp_dir!(), "clean-host-conformance-*"))
    end
end
```

`Pea.Env.ConformanceTest` accepts three options:

- `:env` (required) — the `t:Pea.Env.spec/0` under test. Each test starts a
  fresh instance with `:root` set to a directory inside the test's `:tmp_dir`
  and stops it `on_exit`.
- `:isolated` (default `true`) — when `true`, asserts that an OS environment
  variable set on the BEAM via `System.put_env/2` is not visible to commands in
  the environment. Set `isolated: false` only for host drivers that intentionally
  inherit the BEAM's environment (such as `Pea.Env.Local`).
- `:leftovers` (default `fn -> [] end`) — a zero-arity function returning a
  list of external resources (such as holder PIDs, pod names, or session cache
  directories). The suite asserts that the list after `Pea.Env.stop/1` matches
  the list recorded before `Pea.Env.start/2`.

You can also use the helper functions on `Pea.Env.ConformanceTest`
(`Pea.Env.ConformanceTest.start!/3` and `Pea.Env.ConformanceTest.sh/3`) to write
additional driver-specific tests in the same module:

```elixir
describe "custom environment variables" do
  @describetag :tmp_dir
  setup {Pea.Env.ConformanceTest, :root}

  test "exposes variables passed in :env", ctx do
    env =
      Pea.Env.ConformanceTest.start!(
        {MyApp.Env.CleanHost, env: %{"APP_ENV" => "test"}},
        ctx.root,
        []
      )

    assert Pea.Env.ConformanceTest.sh(env, "echo $APP_ENV") == {0, "test\n"}
  end
end
```
