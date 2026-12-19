defmodule Pea.Tool.Bash do
  @name "bash"

  @default_timeout 120_000
  @default_max_output_bytes Pea.Shell.Output.default(:max_bytes)
  @default_max_file_bytes Pea.Shell.Output.default(:max_file_bytes)
  @default_codemode_max_output_bytes 1_048_576
  @default_progress_interval 100

  # How much wiggle room between the tool's own timeout and the tool runner's deadline
  @reserve Pea.Shell.grace() + 1_000

  @options [
    timeout: [
      type: :pos_integer,
      default: @default_timeout,
      doc:
        "Milliseconds before the command is killed or moved to a background task. " <>
          "Clamped to `Pea.Tool.Context`'s `deadline`. " <>
          "The model may pass `timeout_ms` per call, under the same ceiling."
    ],
    max_output_bytes: [
      type: :pos_integer,
      default: @default_max_output_bytes,
      doc: "Bytes of output shown to the model."
    ],
    codemode_max_output_bytes: [
      type: :pos_integer,
      default: @default_codemode_max_output_bytes,
      doc: "Bytes of output returned to a script."
    ],
    max_file_bytes: [
      type: :pos_integer,
      default: @default_max_file_bytes,
      doc: "Bytes written to the overflow file. Writing stops at this size."
    ],
    progress_interval: [
      type: :pos_integer,
      default: @default_progress_interval,
      doc:
        "Milliseconds between progress chunks, for this call and any background task " <>
          "it starts."
    ],
    output_dir: [
      type: :string,
      doc:
        "Overflow directory in the env. Defaults to `#{Pea.Shell.Output.default_dir()}`. " <>
          "Output over `:max_output_bytes` is written to `bash-<session id>-<tool call id>.log` there."
    ]
  ]

  @moduledoc """
  Runs a shell command with `bash -c` and returns its output.

  ## Options

  Pass options with the tool, as `{Pea.Tool.Bash, timeout: 600_000}`.

  #{NimbleOptions.docs(@options)}

  ## Examples

      iex> Pea.Tool.Bash.execute(%{"command" => "echo hi"}, Pea.Tool.Context.new())
      {:ok, "hi\\n"}

      Pea.Tool.Bash.execute(%{"command" => "exit 3"}, Pea.Tool.Context.new())
      #=> {:error, "bash: exit status 3\\n"}

      Pea.Tool.Bash.execute(%{"command" => "sleep 5", "timeout_ms" => 100}, Pea.Tool.Context.new())
      #=> {:error, "bash: killed after 100ms, along with anything it started\\n"}

      context = Pea.Tool.Context.new(tool_call_id: "c1-1")

      Pea.Tool.call(Pea.Tool.Bash, %{"command" => "echo boom; exit 3"}, context)
      #=> {:ok, %{"output" => "boom\\n", "exit_code" => 3, "truncated" => false, "full_output_path" => nil}}

  ## Progress

  Sends `{:output, chunk}` via `Pea.Tool.Context.progress/2` at most once per
  `:progress_interval` milliseconds.

  ## Env

  The command runs in `context.env`, from a temporary script file in `/tmp/pea`
  that is removed when the command exits. If the env fails to start the command,
  `execute/2` returns `{:error, "bash: <reason>"}`.

  ## Timeout

  A command still running at its timeout becomes a `Pea.BackgroundTask.Bash` and
  keeps running. The result names the task and includes the output collected so
  far. Handover requires a running session (`context.session`),
  `context.caller == :model`, and an env that supports `Pea.Env.handoff/3`;
  otherwise the command is killed.

      Pea.Tool.Bash.execute(%{"command" => "mix phx.server", "timeout_ms" => 5_000}, context)
      #=> {:ok, "bash: still running after 5000ms. It is now background task t7qx2m and keeps running. Actions: stop, logs. Use manage_task.\n[info] Running ..."}

  ## Background

  With `"background": true`, the command starts immediately as a
  `Pea.BackgroundTask.Bash`.

      Pea.Tool.Bash.execute(%{"command" => "rails server", "background" => true}, context)
      #=> {:ok, "Started background task t7qx2m (bash: rails server).\nActions: stop, logs. Use manage_task."}

  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Env
  alias Pea.Shell.Decoder
  alias Pea.Shell.Script
  alias Pea.Shell.Output
  alias Pea.Tool.Context

  @description """
  Run a shell command with `bash -c` and return its output.

  The command runs in the session's root directory. Standard output and standard
  error come back interleaved, as they would in a terminal. There is no stdin: a
  command that reads it sees end-of-file, so nothing interactive will work.

  A command that exits non-zero is reported as an error, with the status and whatever
  it printed. A command still running at its timeout becomes a background task and
  keeps running (returning its task id and manage_task actions, with its exit arriving
  as a notification), or is killed when background handoff is unavailable. Very long
  output is shortened to its end and the whole of it is written to a file, whose path
  comes back with the reply.

  This is also the way to do what the other tools will not: create a directory, move
  or delete a file, or inspect the filesystem.
  """

  @background_description """
  Run the command as a background task instead of waiting for it. Use it for a server, \
  a watcher, or anything that runs longer than a tool call should. The reply names the \
  task and its actions. The task keeps running until it exits or you stop it with \
  manage_task, and its exit reaches you as a notification with its output, shortened \
  and written to a file as above. Do not poll for it. timeout_ms does not apply.
  """

  @output_schema %{
    "type" => "object",
    "properties" => %{
      "output" => %{"type" => "string"},
      "exit_code" => %{"type" => "integer"},
      "truncated" => %{"type" => "boolean"},
      "full_output_path" => %{"type" => ["string", "null"]}
    },
    "required" => ["output", "exit_code", "truncated", "full_output_path"]
  }

  @impl Pea.Tool
  def spec(opts) do
    default_timeout =
      case Keyword.get(opts, :timeout) do
        ms when is_integer(ms) and ms > 0 -> ms
        _ -> @default_timeout
      end

    properties = %{
      "command" => %{
        "type" => "string",
        "minLength" => 1,
        "description" => "The command to run. May span several lines."
      },
      "timeout_ms" => %{
        "type" => "integer",
        "minimum" => 1,
        "description" =>
          "How long to let the command run, in milliseconds. Defaults to " <>
            "#{default_timeout}. A longer value is clamped to the max time the tool run " <>
            "allows."
      },
      "background" => %{
        "type" => "boolean",
        "description" => String.trim(@background_description)
      }
    }

    ToolDecl.new(
      @name,
      String.trim(@description),
      %{"type" => "object", "properties" => properties, "required" => ["command"]},
      output_schema: @output_schema
    )
  end

  @doc """
  Returns `:sequential`.
  """
  @impl Pea.Tool
  def execution_mode, do: :sequential

  @impl Pea.Tool
  def options, do: @options

  @doc """
  Runs `"command"` and returns its output.

  For `:model` callers, returns `{:ok, text}` on exit status `0` (or when
  started/moved to a background task) and `{:error, text}` on a non-zero exit
  status or timeout.

  For `:codemode` callers, returns
  `{:ok, %{"output" => text, "exit_code" => status, "truncated" => boolean, "full_output_path" => path | nil}}`
  for any exit status, and `{:error, message}` on timeout or if `"background": true`
  is passed.
  """
  @impl Pea.Tool
  def execute(arguments, %Context{caller: :codemode} = context) do
    command = Map.fetch!(arguments, "command")

    if Map.get(arguments, "background", false) do
      {:error, "#{@name}: a script cannot start a background task"}
    else
      # A non-zero exit is the command's answer, and the script reads it from exit_code.
      case perform(command, Map.get(arguments, "timeout_ms"), context) do
        {:ok, result} -> {:ok, data(result)}
        {:error, {:command_failed, result}} -> {:ok, data(result)}
        {:error, reason} -> {:error, "#{@name}: " <> describe(reason)}
      end
    end
  end

  def execute(arguments, %Context{} = context) do
    command = Map.fetch!(arguments, "command")
    asked = Map.get(arguments, "timeout_ms")
    background? = Map.get(arguments, "background", false)

    with {:ok, result} <- perform(command, asked, background?, context) do
      {:ok, succeeded(result)}
    else
      {:error, reason} -> {:error, "#{@name}: " <> describe(reason)}
    end
  end

  defp perform(command, _asked, true, %Context{} = context) do
    with {:ok, id, actions} <-
           Pea.BackgroundTask.start(
             context,
             Pea.BackgroundTask.Bash,
             {command, [progress_interval: interval(context)] ++ output_opts(context)}
           ) do
      {:ok, {:started, id, command, actions}}
    end
  end

  defp perform(command, asked, false, context), do: perform(command, asked, context)

  defp perform(command, asked, %Context{} = context) do
    {timeout, clamped} = timeout(asked, context)
    env = Context.env(context)

    trapping? = Process.flag(:trap_exit, true)

    try do
      script = Script.wrap(env, command, context.session_id, context.tool_call_id)

      case Env.run(env, script, context.root) do
        {:ok, ref, handle} ->
          run = %{env: env, ref: ref, handle: handle, command: command, context: context}
          collect(run, new_output(context, clamped), deadline(timeout), timeout)

        {:error, text} ->
          {:error, {:env, text}}
      end
    after
      Process.flag(:trap_exit, trapping?)
    end
  end

  defp data(result) do
    %{
      "output" => result.output,
      "exit_code" => result.status,
      "truncated" => result.truncated?,
      "full_output_path" => full_output_path(result)
    }
  end

  defp full_output_path(%{spilled?: true, spill_error: nil, path: path}), do: path
  defp full_output_path(_result), do: nil

  defp succeeded({:started, id, command, actions}) do
    "Started background task #{id} (#{@name}: #{Pea.BackgroundTask.summary(command)}).\n" <>
      "Actions: #{Pea.BackgroundTask.action_names(actions)}. Use manage_task."
  end

  defp succeeded({:moved, id, timeout, result, actions}) do
    "#{@name}: still running after #{timeout}ms. It is now background task #{id} and keeps " <>
      "running. Actions: #{Pea.BackgroundTask.action_names(actions)}. Use manage_task.\n" <>
      render(result)
  end

  defp succeeded(result) do
    case render(result) do
      "" -> "#{@name}: exit status 0, no output"
      output -> output
    end
  end

  defp render(result), do: Output.render(result) <> clamp(result)

  defp clamp(%{clamped: nil}), do: ""

  defp clamp(%{clamped: ms}) do
    "\n... the timeout was reduced to #{ms}ms, the longest this tool run " <>
      "allows ...\n"
  end

  defp describe({:command_failed, %{status: status} = result}) do
    "exit status #{status}\n" <> render(result)
  end

  defp describe({:timeout, timeout, result}) do
    "killed after #{timeout}ms, along with anything it started\n" <> render(result)
  end

  defp describe({:env, text}), do: text

  defp describe(:no_session) do
    "a background command needs a session to run under, and this call has none"
  end

  defp timeout(asked, %Context{deadline: deadline} = context) do
    wanted = asked || Context.opt(context, :timeout, @default_timeout)

    case deadline do
      nil ->
        {wanted, nil}

      deadline ->
        ceiling = max(deadline - System.monotonic_time(:millisecond) - @reserve, 1)
        if wanted > ceiling, do: {ceiling, ceiling}, else: {wanted, nil}
    end
  end

  defp collect(%{ref: ref} = run, output, deadline, timeout) do
    receive do
      {:pea_env, ^ref, {:data, bytes}} ->
        collect(run, keep(output, bytes), deadline, timeout)

      {:pea_env, ^ref, {:exit, status}} ->
        finished(status, output)

      {:EXIT, from, _reason} when is_port(from) ->
        collect(run, output, deadline, timeout)

      {:EXIT, from, reason} when is_pid(from) ->
        abort(run, output, reason)
    after
      wait(output, deadline) -> tick(run, output, deadline, timeout)
    end
  end

  defp wait(output, deadline) do
    case output.due do
      nil -> remaining(deadline)
      due -> min(remaining(deadline), remaining(due))
    end
  end

  defp tick(run, output, deadline, timeout) do
    cond do
      remaining(deadline) > 0 -> collect(run, report(output), deadline, timeout)
      movable?(run) -> move(run, output, timeout)
      true -> timed_out(run, output, timeout)
    end
  end

  defp timed_out(run, output, timeout) do
    kill(run)

    {:error, {:timeout, timeout, result(output, nil)}}
  end

  # A command still running at its timeout becomes a background task, for a call the
  # model made in a session whose env can hand a command over.
  defp movable?(%{env: env, context: %Context{session: session, caller: caller}}) do
    is_pid(session) and caller == :model and Env.handoff?(env)
  end

  defp move(%{context: context, ref: ref} = run, output, timeout) do
    so_far = result(output, nil)
    adopt = Map.take(run, [:env, :ref, :handle, :command]) |> Map.put(:output, so_far.output)
    opts = [progress_interval: interval(context)] ++ Keyword.delete(output_opts(context), :path)

    case Pea.BackgroundTask.start(context, Pea.BackgroundTask.Bash, {:adopt, adopt, opts}) do
      {:ok, id, actions} ->
        # Messages sent before the handover are here. The task waits for them.
        messages = earlier(ref, [])

        case Pea.BackgroundTask.whereis(context.session_id, id) do
          nil -> :ok
          pid -> send(pid, {:earlier, ref, messages})
        end

        {:ok, {:moved, id, timeout, so_far, actions}}

      {:error, _reason} ->
        timed_out(run, output, timeout)
    end
  end

  defp earlier(ref, acc) do
    receive do
      {:pea_env, ^ref, _event} = message -> earlier(ref, [message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp finished(0, output), do: {:ok, result(output, 0)}
  defp finished(status, output), do: {:error, {:command_failed, result(output, status)}}

  @spec abort(map(), map(), term()) :: no_return()
  defp abort(run, output, reason) do
    kill(run)
    _flushed = last(output)

    exit(reason)
  end

  # Output read after the kill is discarded, with the `:killed` exit.
  defp kill(%{env: env, ref: ref, handle: handle}) do
    :ok = Env.kill(env, handle)
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {:pea_env, ^ref, _message} -> flush(ref)
    after
      0 -> :ok
    end
  end

  ## The output
  #
  # `out` keeps the tail and the file, and `stream` what subscribers are told.

  defp new_output(%Context{} = context, clamped) do
    %{
      out: Output.new(output_opts(context)),
      context: context,
      stream: Decoder.new(),
      interval: interval(context),
      due: nil,
      clamped: clamped
    }
  end

  # The same options reach a background task, so its output is kept the same way.
  defp output_opts(%Context{} = context) do
    [
      max_bytes: max_output_bytes(context),
      max_file_bytes: Context.opt(context, :max_file_bytes, @default_max_file_bytes),
      env: Context.env(context),
      path:
        Output.path(
          Context.opt(context, :output_dir, nil),
          context.session_id,
          context.tool_call_id
        )
    ]
  end

  defp max_output_bytes(%Context{caller: :codemode} = context),
    do: Context.opt(context, :codemode_max_output_bytes, @default_codemode_max_output_bytes)

  defp max_output_bytes(context),
    do: Context.opt(context, :max_output_bytes, @default_max_output_bytes)

  defp keep(output, chunk), do: buffer(%{output | out: Output.keep(output.out, chunk)}, chunk)

  ## What subscribers are told while the command runs
  #
  # Buffered and flushed every `:progress_interval` ms rather than sent per read. Every
  # chunk is a copy into the session and one to each subscriber, so a command printing a line
  # at a time is coalesced into a few messages a second rather than hundreds.
  # `Pea.API.Event` refuses the same cost per token. The first read after a flush sets
  # `due`, and `wait/2` wakes for it. A context with no destination buffers nothing, so
  # a run nobody is watching pays for one function head.

  defp buffer(%{context: %Context{progress: nil}} = output, _chunk), do: output

  defp buffer(output, chunk) do
    %{output | stream: Decoder.buffer(output.stream, chunk), due: output.due || due(output)}
  end

  defp due(output), do: System.monotonic_time(:millisecond) + output.interval

  defp interval(context), do: Context.opt(context, :progress_interval, @default_progress_interval)

  defp report(output) do
    {chunk, stream} = Decoder.flush(output.stream)
    if chunk != "", do: Context.progress(output.context, {:output, chunk})

    %{output | stream: stream, due: nil}
  end

  # Flush any remaining bytes held by the UTF-8 stream decoder when the command exits.
  defp last(output) do
    {chunk, stream} = Decoder.finish(output.stream)
    if chunk != "", do: Context.progress(output.context, {:output, chunk})

    %{output | stream: stream}
  end

  ## Turning the output into what the model reads

  # Every path out of `collect/4` comes through here, which is what makes the last
  # progress flush unconditional.
  defp result(output, status) do
    output = last(output)

    output.out
    |> Output.result()
    |> Map.merge(%{status: status, clamped: output.clamped})
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end
end
