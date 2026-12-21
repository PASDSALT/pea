# How to run a background task

This guide shows how to let a session start and manage commands that outlive a
single tool call, stream their output in a subscriber, and inspect or stop them
from your application. You need a running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Give the session background task tools

Pass `Pea.Tool.Bash`, `Pea.Tool.ManageTask`, and `Pea.Tool.ListTasks` in
`:tools` when starting a session:

```elixir
{:ok, session} =
  Pea.start_session(
    tools: [Pea.Tool.Bash, Pea.Tool.ManageTask, Pea.Tool.ListTasks],
    root: File.cwd!(),
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

:ok = Pea.send(session, "Start the dev server in the background, then tell me the port.")
```

When the model calls `bash` with `"background": true` (or when a foreground
`bash` call hits its timeout in an environment that supports
`c:Pea.Env.handoff/3`), the session starts a `Pea.BackgroundTask.Bash` process
and returns the task id and available actions:

```text
Started background task t7qx2m (bash: mix phx.server).
Actions: stop, logs. Use manage_task.
```

The model can read recent output with `manage_task` (`action: "logs"`), stop the
task with `manage_task` (`action: "stop"`), or list active tasks with
`list_tasks`. When a background command exits on its own, the session delivers a
notification containing its exit status and recent output so the model can
react on a new turn.

## Match task events in a subscriber

Subscribers receive three task lifecycle events on `{:pea_session, session_id, event}`:

```elixir
{:task_started, id, info}      # info is %{kind: "bash", summary: "mix phx.server"}
{:task_output, id, chunk}      # incremental output chunk from the task
{:task_stopped, id, reason}    # exit reason (:shutdown when stopped via "stop")
```

Add `handle_info/2` clauses to your subscriber to display or log task activity:

```elixir
def handle_info({:pea_session, _session, {:task_started, id, %{kind: kind, summary: summary}}}, session) do
  IO.puts("[#{id}] started #{kind}: #{summary}")
  {:noreply, session}
end

def handle_info({:pea_session, _session, {:task_output, id, chunk}}, session) do
  IO.write("[#{id}] #{chunk}")
  {:noreply, session}
end

def handle_info({:pea_session, _session, {:task_stopped, id, reason}}, session) do
  IO.puts("[#{id}] stopped: #{inspect(reason)}")
  {:noreply, session}
end
```

When a task sends a notification (such as when a shell command exits or a task
crashes), subscribers also receive a `Pea.Session.Entry.Notification` in
`{:entries, entries}` with `source` set to `"task:<id>"`. See
[How to send a notification](how-to-send-a-notification.md).

## Inspect and control tasks from the host

Use `Pea.tasks/1` to list a session's running tasks and `Pea.task_action/5` to
invoke actions directly from Elixir:

```elixir
[%{id: "t7qx2m", kind: "bash", summary: "mix phx.server", actions: actions}] =
  Pea.tasks(session)

Enum.map(actions, &elem(&1, 0))
#=> ["stop", "logs"]

{:ok, tail} = Pea.task_action(session, "t7qx2m", "logs", %{"tail_bytes" => 500})
{:ok, _summary} = Pea.task_action(session, "t7qx2m", "stop")

Pea.tasks(session)
#=> []
```

`Pea.task_action/5` returns `{:error, :not_found}` if the session or task id is
not running, or `{:error, message}` if the action name is not supported by the
task. Pass `:timeout` in options to change the call timeout (default `30_000`
ms).

## Stop tasks when stopping a session

- Calling `Pea.interrupt/2` aborts the current turn in flight, but leaves all
  running background tasks untouched.
- Calling `Pea.stop_session/1` stops the session and terminates all of its
  background tasks.

`Pea.Runtime.Telemetry` emits `[:pea, :session, :task, :start]` and
`[:pea, :session, :task, :stop]` for every background task. To implement a
custom background task beyond shell commands, see
[How to write a background task](how-to-write-a-background-task.md).
