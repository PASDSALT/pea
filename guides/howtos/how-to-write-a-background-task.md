# How to write a background task

This guide shows how to implement the `Pea.BackgroundTask` behaviour for a
long-running process owned by a session, start it from a `Pea.Tool`, and test it
with `Pea.BackgroundTask.ConformanceTest`. To run and manage background tasks in
a session, see
[How to run a background task](how-to-run-a-background-task.md).

## Implement the Pea.BackgroundTask behaviour

Create a module that declares `@behaviour Pea.BackgroundTask` and implements
`c:Pea.BackgroundTask.init/2`, `c:Pea.BackgroundTask.describe/1`,
`c:Pea.BackgroundTask.actions/1`, `c:Pea.BackgroundTask.handle_action/3`, and
`c:Pea.BackgroundTask.handle_info/2`.

The example below watches a directory using the `file_system` library, logs each
file event to the task's output ring, and sends a notification to the session:

```elixir
defmodule MyApp.Task.Watch do
  @behaviour Pea.BackgroundTask

  @impl Pea.BackgroundTask
  def init(path, _context) do
    {:ok, watcher} = FileSystem.start_link(dirs: [path])
    FileSystem.subscribe(watcher)

    {:ok, %{path: path, watcher: watcher, seen: 0}}
  end

  @impl Pea.BackgroundTask
  def describe(state) do
    %{kind: "watch", summary: "#{state.path}, #{state.seen} changes"}
  end

  @impl Pea.BackgroundTask
  def actions(_state) do
    [{"reset", "Set the change count back to zero."}]
  end

  @impl Pea.BackgroundTask
  def handle_action("reset", _args, state) do
    {:reply, {:ok, "reset"}, %{state | seen: 0}, [{:log, "reset\n"}]}
  end

  @impl Pea.BackgroundTask
  def handle_info({:file_event, _watcher, {path, events}}, state) do
    line = "#{path}: #{Enum.join(events, ", ")}\n"
    next_state = %{state | seen: state.seen + 1}

    {:noreply, next_state, [{:log, line}, {:notify, line}]}
  end

  def handle_info(_other, state), do: {:noreply, state, []}
end
```

Keep these contract details in mind:

- **Standard actions** — Every background task automatically supports `"stop"`
  and `"logs"` in addition to the actions returned by
  `c:Pea.BackgroundTask.actions/1`. `c:Pea.BackgroundTask.handle_action/3` is
  called only for your custom actions (and may be omitted if `actions/1` returns
  `[]`).
- **Action replies** — `c:Pea.BackgroundTask.handle_action/3` replies with
  `{:ok, content}` or `{:error, content}`, which `Pea.Tool.ManageTask` returns
  directly to the model.
- **Effects** — `c:Pea.BackgroundTask.handle_action/3` and
  `c:Pea.BackgroundTask.handle_info/2` return a list of `t:Pea.BackgroundTask.effect/0`
  tuples:
  - `{:log, chunk}` appends `chunk` to the task's output ring and emits
    `{:task_output, id, chunk}` to session subscribers.
  - `{:notify, content}` delivers a notification from `"task:<id>"` to the
    session.
  - `{:notify, content, :logs}` delivers a notification with the recent output
    ring appended.
  - `{:event, event}` dispatches `event` directly to the session's subscribers.
- **Exits and cleanup** — The task process traps exits, so linked process exits
  arrive in `c:Pea.BackgroundTask.handle_info/2` as `{:EXIT, pid, reason}`.
  Implement `c:Pea.BackgroundTask.terminate/2` to clean up resources opened in
  `c:Pea.BackgroundTask.init/2`. Exits with `:normal` or `:shutdown` are silent;
  any other exit reason sends a crash notification to the session.

Refer to `Pea.BackgroundTask` and `Pea.BackgroundTask.Context` for all callback
signatures and options.

## Start the task from a tool

Inside a tool's `c:Pea.Tool.execute/2` callback, call
`Pea.BackgroundTask.start/4` with the tool's `Pea.Tool.Context`, your task
module, and the initial argument. Report the returned task id and action names
to the model:

```elixir
defmodule MyApp.Tools.Watch do
  @behaviour Pea.Tool

  @impl Pea.Tool
  def spec(_opts) do
    Pea.API.ToolDecl.new("watch", "Watch a directory and report each change.", %{
      "type" => "object",
      "properties" => %{"path" => %{"type" => "string", "minLength" => 1}},
      "required" => ["path"]
    })
  end

  @impl Pea.Tool
  def options, do: []

  @impl Pea.Tool
  def execution_mode, do: :parallel

  @impl Pea.Tool
  def execute(%{"path" => path}, context) do
    resolved = Path.expand(path, context.root)

    case Pea.BackgroundTask.start(context, MyApp.Task.Watch, resolved) do
      {:ok, id, actions} ->
        names = Pea.BackgroundTask.action_names(actions)

        {:ok,
         "Started background task #{id} (watch: #{path}).\n" <>
           "Actions: #{names}. Use manage_task."}

      {:error, :no_session} ->
        {:error, "watch: requires a running session"}

      {:error, reason} ->
        {:error, "watch: #{inspect(reason)}"}
    end
  end
end
```

Include `Pea.Tool.ManageTask` and `Pea.Tool.ListTasks` alongside your tool in
the session's `:tools` list so the model can interact with the task. See
[How to write a tool](how-to-write-a-tool.md).

## Test the task with ConformanceTest

Use `Pea.BackgroundTask.ConformanceTest` in your ExUnit test module to verify
that your task satisfies the behaviour contract, and use
`Pea.BackgroundTask.ConformanceTest.start/3` to test task-specific behavior
without starting a full session:

```elixir
defmodule MyApp.Task.WatchTest do
  use ExUnit.Case, async: true

  use Pea.BackgroundTask.ConformanceTest,
    task: MyApp.Task.Watch,
    arg: System.tmp_dir!()

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.ConformanceTest

  @tag :tmp_dir
  test "notifies on file changes and updates summary", %{tmp_dir: dir} do
    {:ok, pid} = ConformanceTest.start(MyApp.Task.Watch, dir)

    File.write!(Path.join(dir, "a.txt"), "hi")

    assert_receive {:pea_task, "t1", {:notify, [%Pea.Content.Text{text: text}]}}, 2_000
    assert text =~ "a.txt"

    assert {:ok, %{summary: summary}} = BackgroundTask.describe(pid)
    assert summary =~ "1 changes"

    assert {:ok, "reset"} = BackgroundTask.action(pid, "reset", %{})
    assert {:ok, %{summary: summary}} = BackgroundTask.describe(pid)
    assert summary =~ "0 changes"
  end
end
```
