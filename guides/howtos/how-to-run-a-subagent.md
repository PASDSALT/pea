# How to run a subagent

This guide shows how to let a session start child agent sessions
(`Pea.BackgroundTask.Agent`) to work in parallel, configure the subagent presets
available to the model, and stream or steer a subagent from your application.
You need a running session; see
[How to run an agent session](how-to-run-an-agent-session.md).

## Configure subagent types and tools

Add `Pea.Tool.Agent`, `Pea.Tool.ManageTask`, and `Pea.Tool.ListTasks` to the
parent session's `:tools`. Configure `:types` on `Pea.Tool.Agent` as a map of
preset names to child session options (plus a `:description` shown to the
model):

```elixir
model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")

agent_tool =
  {Pea.Tool.Agent,
   types: %{
     "default" => [
       description: "A general assistant.",
       tools: [Pea.Tool.Read]
     ],
     "explore" => [
       description: "Reads code and reports what it found. Never writes.",
       system: "You read code and report. You never write.",
       tools: [Pea.Tool.Read, Pea.Tool.Bash]
     ]
   }}

{:ok, session} =
  Pea.start_session(
    tools: [
      Pea.Tool.Read,
      Pea.Tool.Edit,
      agent_tool,
      Pea.Tool.ManageTask,
      Pea.Tool.ListTasks
    ],
    root: File.cwd!(),
    model: model
  )

:ok =
  Pea.send(
    session,
    "Have an explore agent find every call to Pea.send/2 while you read mix.exs."
  )
```

Each subagent runs as a `Pea.BackgroundTask.Agent`:

- The child session inherits the parent's `:model`, `:root`, `:storage`, and
  `:retry` unless overridden in the type's keyword list, and shares the parent's
  `:env`.
- The child's `:system`, `:tools`, and `:compactor` come strictly from the
  selected type. `Pea.Tool.Agent` is automatically stripped from a child's
  `:tools` so subagents only nest one level deep.
- When the model calls `agent`, the tool returns the background task id and its
  actions (`send, stop, logs`):

  ```text
  Started background task t7qx2m (agent: explore).
  Actions: send, stop, logs. Use manage_task. The agent's report arrives as a notification.
  ```

- When the subagent finishes its turn, the parent session receives a
  notification (`source: "task:<id>"`) with the subagent's final reply and
  remains alive so the parent can send follow-up instructions with `manage_task`
  (`action: "send"`) or stop it (`action: "stop"`).

## Stream subagent events in a subscriber

Every event emitted by a child session is forwarded to the parent session's
subscribers tagged with the child's own `session_id`. Match on a session id
different from the parent's to separate subagent output from the parent's stream:

```elixir
def handle_info({:pea_session, child_id, {:text_delta, _index, delta}}, parent_id)
    when child_id != parent_id do
  IO.write("[#{child_id}] #{delta}")
  {:noreply, parent_id}
end
```

The background task lifecycle events (`{:task_started, id, info}`,
`{:task_output, id, chunk}`, and `{:task_stopped, id, reason}`) are emitted
under the parent's `session_id`.

## Steer or stop a subagent from the host

Running subagents appear in `Pea.tasks/1` with `kind: "agent"`. Use
`Pea.task_action/5` to send a message to a subagent, read its output ring, or
stop it from Elixir:

```elixir
[%{id: id, kind: "agent"}] = Pea.tasks(session)

{:ok, _reply} =
  Pea.task_action(session, id, "send", %{"message" => "Focus on lib/pea/runtime/."})

{:ok, _summary} = Pea.task_action(session, id, "stop")
```

Calling `Pea.stop_session/1` on the parent stops all running subagents along
with the parent session. See
[How to run a background task](how-to-run-a-background-task.md) for more on
managing background tasks.
