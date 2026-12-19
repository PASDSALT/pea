# Environments

This page explains `Pea.Env`, the abstraction representing the computer where a
session's tools run commands and access files: why an environment lives for the
entire session rather than a single command, why file operations belong to the
same behaviour as shell commands, and how `Pea.Env` relates to background tasks
and subagents.

## A computer for the session, not a sandbox per command

When an agent uses a shell and file tools to work on a project, it expects the
workspace to behave like a persistent machine across turns:

- A scratch file or build artifact written to `/tmp` in one tool call should
  still exist in the next tool call.
- A background server started with `&` (or promoted to a background task) should
  stay running and be visible to `ps`, `curl`, or `pkill` in later commands.
- Packages or dependencies installed during a session should remain installed
  until the session ends.

If a harness creates a fresh sandbox container or namespace for each individual
`bash` invocation, every command starts with a blank `/tmp` and an empty process
table. Background servers die as soon as the command that launched them exits,
and a later command cannot inspect or signal processes started earlier in the
session.

In Pea, an environment (`t:Pea.Env.t/0`) is scoped to the **session**.
`Pea.Runtime.SessionSupervisor` starts the environment before `Pea.Runtime.Server`
and stops it only after the session and all of its background tasks have
terminated. Whether the driver is `Pea.Env.Local` on the host, a Linux
bubblewrap namespace holder, a Podman pod, or a remote VM, every command in the
session executes inside that same long-lived environment.

## Why files and commands share one behaviour

`Pea.Env` defines callbacks for both running bash commands (`c:Pea.Env.run/3`,
`c:Pea.Env.kill/2`, `c:Pea.Env.handoff/3`) and reading and writing files
(`c:Pea.Env.read/3`, `c:Pea.Env.write/3`, `c:Pea.Env.append/3`,
`c:Pea.Env.stat/2`). The core file tools—`Pea.Tool.Read`, `Pea.Tool.Write`, and
`Pea.Tool.Edit`—never call Elixir's `File` module directly; they route every
operation through `Pea.Tool.FS`, which calls `Pea.Env`.

Putting file operations on the environment behaviour solves two problems at
once:

1. **Consistent view of the filesystem.** Even on a single machine, an isolated
   driver such as bubblewrap or Podman gives each session its own private `/tmp`
   and restricts which host paths are mounted. On a remote VM driver, the
   workspace does not exist on the BEAM host at all—file reads and writes travel
   over SFTP or an RPC API. Because `Pea.Tool.Read`, `Pea.Tool.Write`,
   `Pea.Tool.Edit`, and `Pea.Tool.Bash` all go through the same `Pea.Env`, a
   file written by `Pea.Tool.Write` or spilled by `Pea.Tool.Bash` into
   `/tmp/pea` is always readable by both `Pea.Tool.Read` and `cat` in bash.
2. **Driver-owned isolation policies.** A local sandbox, a container pod, and a
   remote microVM enforce isolation in completely different ways (mount tables,
   container volumes, VM disks, DNS egress filters). Rather than baking a
   host-path policy struct into Pea core that only makes sense for local bind
   mounts, `Pea.Env` lets each driver enforce its own boundaries and return
   standard POSIX error atoms (`:eacces`, `:erofs`, `:enoent`) when a tool asks
   for a forbidden path.

## Base environment vs. per-session `:setup`

Preparing an environment for an agent typically involves two kinds of work with
very different timescales:

- **Slow base provisioning** — installing OS packages, language toolchains, or
  starting sidecar services like PostgreSQL. This is specific to the driver:
  host paths mounted read-only in bubblewrap, a container image or Kubernetes
  Pod YAML in Podman, or a golden VM snapshot in a remote driver.
- **Fast per-session delta** — checking out a branch, running `mix deps.get`, or
  migrating a test database inside the workspace before the first turn starts.

`Pea.Env.start/2` handles the per-session delta uniformly across all drivers via
the `:setup` option. After the driver's `c:Pea.Env.start/1` callback returns,
`Pea.Env.start/2` runs the `:setup` bash command inside the environment's root.
If `:setup` exits non-zero, `Pea.Env.start/2` tears the environment down
immediately with `Pea.Env.stop/1` and fails the session start before the model
is ever called.

## Command lifecycle, process groups, and handoff

Shell commands run by an LLM agent behave differently from typical application
subprocesses:

- A command may spawn child processes (compilers, test runners, browser drivers)
  that outlive the top-level `bash` process if the command times out or is
  interrupted.
- Conversely, a command may intentionally start a background daemon with `&` and
  exit `0`, expecting the daemon to keep running while the tool call finishes
  immediately.
- A command started in the foreground (such as `mix phx.server` or a long test
  suite) may still be running when `Pea.Tool.Bash` reaches its timeout.

`Pea.Env` addresses these three cases through its command contract:

- **Process-group kill vs. session teardown.** `Pea.Env.kill/2` kills the
  command and its process group, cleaning up child processes spawned by a timed-out
  or aborted command, while leaving processes started in a new session (`setsid`
  or background daemons) alive. `Pea.Env.stop/1`, called when the session itself
  stops, destroys the entire environment (the namespace holder, container pod,
  or VM) so nothing can leak past the session's lifetime.
- **Foreground-to-background handoff.** When a driver implements the optional
  `c:Pea.Env.handoff/3` callback (which `Pea.Env.Port` provides out of the box),
  `Pea.Tool.Bash` does not have to kill a foreground command that reaches its
  timeout. Instead, `Pea.Tool.Bash` starts a `Pea.BackgroundTask.Bash` process
  and calls `Pea.Env.handoff/3` to redirect the running command's future
  `{:pea_env, ref, ...}` messages to the background task. The model receives the
  output collected so far along with the new task id, and the command continues
  uninterrupted in the background.

## Subagents and shared environments

When a session spawns a subagent via `Pea.Tool.Agent` (`Pea.BackgroundTask.Agent`),
the child session is working on the same workspace on behalf of the parent.
Starting a second container or VM for the subagent would be slow and would hide
the parent's uncommitted files and running services from the child.

Instead, `Pea.BackgroundTask.Agent` passes the parent's environment to the child
session as `env: {:shared, env}`. `Pea.Runtime.SessionSupervisor` treats
`{:shared, env}` as an unowned reference: the child's tools run inside the exact
same environment as the parent, and when the child session finishes and stops,
the supervisor leaves the shared environment running for the parent. Host
applications can use the same `{:shared, env}` option directly to coordinate
multiple top-level sessions in one workspace.

## Host boundaries: what stays outside the env

`Pea.Env` isolates the tools that act on the workspace (`Pea.Tool.Bash`,
`Pea.BackgroundTask.Bash`, `Pea.Tool.Read`, `Pea.Tool.Write`, `Pea.Tool.Edit`,
and custom tools that use `Pea.Tool.Context.env/1`).

By design, the BEAM node itself, model API requests, `Pea.Storage`, and
`Pea.Tool.Codemode`'s JavaScript runtime process run on the host. When a
codemode script executes, the JavaScript engine runs in its own sandboxed
runtime process on the host and invokes Pea tools over RPC; those tool calls
then execute inside the session's `Pea.Env` just as direct model tool calls do.

## Where to go next

- See [How to run a session in an env](../howtos/how-to-run-a-session-in-an-env.md) to
  configure `:env`, `:setup`, and `{:shared, env}` on a session.
- See [How to write an env driver](../howtos/how-to-write-an-env-driver.md) to implement a
  custom `Pea.Env` backend and test it with `Pea.Env.ConformanceTest`.
- Read [Core and runtime](core-and-runtime.md) for how `Pea.Runtime.SessionSupervisor`
  manages the lifecycle of a session and its environment.
- Consult `Pea.Env`, `Pea.Env.Local`, `Pea.Env.Port`, and `Pea.Tool.FS` for API
  details.
