defmodule Pea.BackgroundTask.Bash do
  # Set before the moduledoc so the default it quotes is the one the code reads.
  @default_progress_interval 100

  @moduledoc """
  Runs a shell command as a background task.

  `Pea.Tool.Bash` starts one when called with `"background": true` or when a
  foreground command exceeds its timeout. The command runs with `bash` in
  `context.root` inside `context.env`, with stdin from `/dev/null` and stderr
  interleaved into stdout. Stopping the task kills the command and its process
  group. Supports only the standard `"stop"` and `"logs"` actions.

      {:ok, "t7qx2m", [{"stop", _}, {"logs", _}]} =
        Pea.BackgroundTask.start(context, Pea.BackgroundTask.Bash, "rails server")

  ## Options

  `init/2` accepts `command`, `{command, opts}`, or `{:adopt, run, opts}` (used
  by `Pea.Tool.Bash` to hand over a running command).

    * `:progress_interval` - milliseconds between output chunks. Defaults to
      `#{@default_progress_interval}`.
    * `:max_bytes` - maximum output bytes included in the exit notification.
      Defaults to `#{Pea.Shell.Output.default(:max_bytes)}`.
    * `:max_file_bytes` - maximum bytes written to the overflow file. Defaults to
      `#{Pea.Shell.Output.default(:max_file_bytes)}`.
    * `:path` - overflow file path inside the env. Defaults to
      `bash-<session id>-<tool call id>.log` in `#{Pea.Shell.Output.default_dir()}`.

  ## Output

  Output reaches subscribers as `{:task_output, id, chunk}`, at most once per
  `:progress_interval`, and is kept in the task's ring buffer for `"logs"`.

  When total output exceeds `:max_bytes`, the full output is written to the
  overflow file up to `:max_file_bytes`.

  ## Exit

  When the command exits, the task sends a notification and stops. The
  notification contains the exit status and the command's output (truncated to
  the last `:max_bytes` with the overflow file path when over the limit, or
  `"(no output)"` when empty):

      [
        %Pea.Content.Text{text: "bash task exited with status 0: make"},
        %Pea.Content.Text{text: "built\\n"}
      ]
  """

  @behaviour Pea.BackgroundTask

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.Context
  alias Pea.Content
  alias Pea.Env
  alias Pea.Shell.Decoder
  alias Pea.Shell.Script
  alias Pea.Shell.Output

  @impl Pea.BackgroundTask
  def init(command, context) when is_binary(command), do: init({command, []}, context)

  # A command `Pea.Tool.Bash` started and hands over. Its messages come here from
  # now on. The ones the tool received first arrive as one `{:earlier, ref, messages}`
  # after the start, and later messages wait for them.
  def init({:adopt, %{env: env, ref: ref, handle: handle, command: command} = run, opts}, context) do
    :ok = Env.handoff(env, handle, self())
    path = Keyword.get_lazy(opts, :path, fn -> default_path(context, "-" <> context.task_id) end)

    {:ok,
     %{
       command: command,
       interval: Keyword.get(opts, :progress_interval, @default_progress_interval),
       env: env,
       ref: ref,
       handle: handle,
       stream: Decoder.new(),
       out:
         Output.new(opts |> Keyword.put(:path, path) |> Keyword.put_new(:env, env)) |> kept(run),
       flush: nil,
       held: []
     }}
  end

  def init({command, opts}, %Context{root: root} = context)
      when is_binary(command) and is_list(opts) do
    interval = Keyword.get(opts, :progress_interval, @default_progress_interval)
    path = Keyword.get_lazy(opts, :path, fn -> default_path(context) end)
    env = env(context)

    script = Script.wrap(env, command, context.session_id, context.tool_call_id)

    case Env.run(env, script, root) do
      {:ok, ref, handle} ->
        {:ok,
         %{
           command: command,
           interval: interval,
           env: env,
           ref: ref,
           handle: handle,
           stream: Decoder.new(),
           out: Output.new(opts |> Keyword.put(:path, path) |> Keyword.put_new(:env, env)),
           flush: nil
         }}

      {:error, text} ->
        {:error, {:env, text}}
    end
  end

  defp env(%Context{env: nil, root: root}), do: Env.Local.env(root)

  defp env(%Context{env: env}), do: env

  defp default_path(%Context{session_id: session_id, tool_call_id: tool_call_id}, suffix \\ "") do
    Output.path(nil, session_id, tool_call_id && tool_call_id <> suffix)
  end

  # What the tool's command printed before the handover, for the exit notification.
  defp kept(out, %{output: output}) when is_binary(output) and output != "",
    do: Output.keep(out, output)

  defp kept(out, _run), do: out

  @impl Pea.BackgroundTask
  def describe(%{command: command}) do
    %{kind: "bash", summary: BackgroundTask.summary(command)}
  end

  @impl Pea.BackgroundTask
  def actions(_state), do: [{"wait", "Wait for the command to exit. Takes optional timeout_ms."}]

  @impl Pea.BackgroundTask
  def handle_info({:earlier, ref, messages}, %{ref: ref, held: held} = state) do
    Enum.reduce(messages ++ Enum.reverse(held), {:noreply, Map.delete(state, :held), []}, fn
      message, {:noreply, state, effects} ->
        case handle_info(message, state) do
          {:noreply, state, more} -> {:noreply, state, effects ++ more}
          {:stop, reason, state, more} -> {:stop, reason, state, effects ++ more}
        end

      _message, stopped ->
        stopped
    end)
  end

  def handle_info({:pea_env, ref, _event} = message, %{ref: ref, held: held} = state) do
    {:noreply, %{state | held: [message | held]}, []}
  end

  def handle_info({:pea_env, ref, {:data, bytes}}, %{ref: ref} = state) do
    state = %{
      state
      | stream: Decoder.buffer(state.stream, bytes),
        out: Output.keep(state.out, bytes)
    }

    {:noreply, scheduled(state), []}
  end

  def handle_info(:flush, state) do
    {chunk, stream} = Decoder.flush(state.stream)

    {:noreply, %{state | stream: stream, flush: nil}, log(chunk)}
  end

  def handle_info({:pea_env, ref, {:exit, status}}, %{ref: ref} = state) do
    {chunk, stream} = Decoder.finish(state.stream)
    note = "bash task exited with status #{status}: #{BackgroundTask.summary(state.command)}"
    content = [Content.text(note), Content.text(rendered(state.out))]

    {:stop, :normal, %{state | ref: nil, stream: stream}, log(chunk) ++ [{:notify, content}]}
  end

  def handle_info(_other, state), do: {:noreply, state, []}

  @impl Pea.BackgroundTask
  def terminate(_reason, %{ref: ref, env: env, handle: handle})
      when is_reference(ref) do
    Env.kill(env, handle)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp rendered(out) do
    case Output.render(Output.result(out)) do
      "" -> "(no output)"
      text -> text
    end
  end

  # One timer at a time, so a chatty command is reported ten times a second and no more.
  defp scheduled(%{flush: nil} = state) do
    %{state | flush: Process.send_after(self(), :flush, state.interval)}
  end

  defp scheduled(state), do: state

  defp log(""), do: []
  defp log(chunk), do: [{:log, chunk}]
end
