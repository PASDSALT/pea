# How to run a session in an env

This guide shows how to configure the `Pea.Env` environment where a session's
tools run commands and file operations, run a one-time setup command when the
session starts, and share a running environment across multiple sessions. You
need a running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Pass an env to a session

By default, every session starts `Pea.Env.Local` on `:root` (which defaults to
`File.cwd!/0`), running shell commands and file operations directly on the host
with no isolation.

To run a session inside another `Pea.Env` driver, pass a `t:Pea.Env.spec/0`
(`module` or `{module, opts}`) as `:env` to `Pea.start_session/1`:

```elixir
{:ok, session} =
  Pea.start_session(
    env: {MyApp.Env.Sandbox, network: false, read_only: ["/opt/toolchains"]},
    root: "/home/me/app",
    tools: [
      Pea.Tool.Read,
      Pea.Tool.Write,
      Pea.Tool.Edit,
      Pea.Tool.Bash
    ],
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

When the session starts:

- `Pea.Runtime.SessionSupervisor` starts the environment with `:root` and
  `:session_id` before starting the session process.
- `Pea.Tool.Bash`, `Pea.BackgroundTask.Bash`, `Pea.Tool.Read`, `Pea.Tool.Write`,
  and `Pea.Tool.Edit` route all commands and file reads/writes through that
  environment.
- The environment persists for the lifetime of the session: files written to
  `/tmp`, background processes started with `&`, and installed packages remain
  available across tool calls.
- Subagents started with `Pea.Tool.Agent` (`Pea.BackgroundTask.Agent`)
  automatically share the parent session's environment.
- Calling `Pea.stop_session/1` stops the session and its background tasks first,
  then calls `Pea.Env.stop/1` to tear down the environment.

## Run a setup command on startup

Pass `:setup` in the `:env` options to run a bash command once in `:root` right
after the driver starts and before the session accepts turns:

```elixir
{:ok, session} =
  Pea.start_session(
    env: {Pea.Env.Local, setup: "mix deps.get && mix compile"},
    root: "/home/me/app",
    tools: [Pea.Tool.Bash],
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )
```

`:setup` is handled by `Pea.Env.start/2` and works with any `Pea.Env` driver.

If the driver cannot start or the `:setup` command exits with a non-zero
status, `Pea.Env.start/2` stops the environment and `Pea.start_session/1`
returns `{:error, {:shutdown, {:env, reason}}}`:

```elixir
{:error, {:shutdown, {:env, reason}}} =
  Pea.start_session(
    env: {Pea.Env.Local, setup: "echo 'missing database' >&2; exit 1"},
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

reason
#=> "setup exited 1: missing database"
```

## Share an env across sessions

To let multiple sessions work in the same environment—or to keep an environment
alive across `Pea.stop_session/1` calls—start the environment yourself with
`Pea.Env.start/2` and pass `{:shared, env}` as `:env`:

```elixir
{:ok, env} =
  Pea.Env.start(
    {Pea.Env.Local, setup: "mkdir -p /tmp/shared-work"},
    root: File.cwd!(),
    session_id: "workspace-1"
  )

model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")

{:ok, planner} =
  Pea.start_session(
    env: {:shared, env},
    tools: [Pea.Tool.Read, Pea.Tool.Write],
    model: model
  )

{:ok, worker} =
  Pea.start_session(
    env: {:shared, env},
    tools: [Pea.Tool.Read, Pea.Tool.Edit, Pea.Tool.Bash],
    model: model
  )
```

A session configured with `{:shared, env}` never stops `env` when the session
terminates. When all sessions are finished with the shared environment, stop it
explicitly with `Pea.Env.stop/1`:

```elixir
:ok = Pea.stop_session(planner)
:ok = Pea.stop_session(worker)
:ok = Pea.Env.stop(env)
```

## Access the env from a custom tool

Inside a custom tool's `c:Pea.Tool.execute/2` callback, fetch the session's
`t:Pea.Env.t/0` with `Pea.Tool.Context.env/1`. Use `Pea.Tool.FS` for file
operations and `Pea.Env.run/3` for commands so your tool operates inside the
session's environment rather than directly on the host filesystem:

```elixir
def execute(%{"path" => path}, %Pea.Tool.Context{} = context) do
  env = Pea.Tool.Context.env(context)
  resolved = Pea.Tool.FS.resolve(path, context)

  case Pea.Tool.FS.read(env, resolved) do
    {:ok, bytes} -> {:ok, bytes}
    {:error, reason} -> {:error, "my_tool: #{Pea.Tool.FS.describe(reason)}"}
  end
end
```

See [How to write a tool](how-to-write-a-tool.md) for more on building tools and
[How to write an env driver](how-to-write-an-env-driver.md) to implement a
custom `Pea.Env` backend.
