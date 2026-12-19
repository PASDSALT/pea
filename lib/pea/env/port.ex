defmodule Pea.Env.Port do
  @moduledoc """
  Spawns a host executable in a BEAM port and streams its output as `Pea.Env`
  messages.

  An env driver whose commands run as host processes can delegate
  `c:Pea.Env.run/3`, `c:Pea.Env.kill/2`, and `c:Pea.Env.handoff/3` to `run/3`,
  `kill/1`, and `handoff/2`. Stderr is merged into stdout.

      {:ok, ref, handle} =
        Pea.Env.Port.run("/usr/bin/nsenter", ["--target", pid, "--", "bash", "-c", command])

      # the caller receives {:pea_env, ref, {:data, bytes}}, then {:pea_env, ref, {:exit, status}}

      :ok = Pea.Env.Port.kill(handle)
      # the caller receives {:pea_env, ref, {:exit, :killed}}

  Each command runs in a dedicated process that owns the port and monitors the
  recipient process. If the recipient exits, the command is killed. `handoff/2`
  transfers the monitor and subsequent messages to another process.
  """

  # How long kill/1 and handoff/2 wait for the port owner to reply, in ms.
  @kill_timeout 5_000

  @typedoc "The port-owner PID returned by `run/3` and passed to `kill/1` and `handoff/2`."
  @type handle :: pid()

  @doc """
  Starts `executable` with `args` and streams its output to the calling process.

  Returns `{:error, reason}` when the executable cannot be started.

  ## Options

    * `:cd` - working directory on the host. Defaults to `"/"`.
    * `:kill` - `fun(os_pid)` used to signal the process on `kill/1` or caller
      exit. Defaults to `&Pea.Shell.kill_group/1`.
  """
  @spec run(Path.t(), [String.t()], keyword()) ::
          {:ok, reference(), handle()} | {:error, String.t()}
  def run(executable, args, opts \\ []) when is_binary(executable) and is_list(args) do
    caller = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> command(caller, ref, executable, args, opts) end)

    receive do
      {^ref, :started} ->
        Process.demonitor(monitor, [:flush])
        {:ok, ref, pid}

      {^ref, {:error, reason}} ->
        Process.demonitor(monitor, [:flush])
        {:error, "#{executable} did not start: #{:file.format_error(reason)}"}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, "#{executable} did not start: #{Exception.format_exit(reason)}"}
    end
  end

  @doc """
  Kills a command started by `run/3`.

  Stops the command via `Pea.Shell.kill/2` (waiting up to
  `#{Pea.Shell.grace()}` ms for the port to exit) and sends
  `{:pea_env, ref, {:exit, :killed}}` to the recipient. Returns `:ok` if the
  command has already exited.
  """
  @spec kill(handle()) :: :ok
  def kill(pid) when is_pid(pid) do
    monitor = Process.monitor(pid)
    send(pid, {:kill, self(), monitor})

    receive do
      {^monitor, :killed} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :ok
    after
      @kill_timeout ->
        Process.demonitor(monitor, [:flush])
        :ok
    end
  end

  @doc """
  Redirects subsequent messages for `handle` to `pid` and switches the exit
  monitor to `pid`.

  Returns `:ok` once the transfer completes, or if the command has already
  exited.
  """
  @spec handoff(handle(), pid()) :: :ok
  def handoff(handle, pid) when is_pid(handle) and is_pid(pid) do
    monitor = Process.monitor(handle)
    send(handle, {:handoff, pid, self(), monitor})

    receive do
      {^monitor, :handed_off} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, ^handle, _reason} ->
        :ok
    after
      @kill_timeout ->
        Process.demonitor(monitor, [:flush])
        :ok
    end
  end

  defp command(caller, ref, executable, args, opts) do
    case open(executable, args, Keyword.get(opts, :cd, "/")) do
      {:ok, port} ->
        caller_monitor = Process.monitor(caller)
        send(caller, {ref, :started})
        forward(state(caller, caller_monitor, ref, port, opts))

      {:error, reason} ->
        send(caller, {ref, {:error, reason}})
    end
  end

  defp open(executable, args, cd) do
    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :exit_status,
       :stderr_to_stdout,
       {:args, args},
       {:cd, cd}
     ])}
  rescue
    e in ErlangError -> {:error, e.original}
  end

  defp state(caller, caller_monitor, ref, port, opts) do
    %{
      caller: caller,
      caller_monitor: caller_monitor,
      ref: ref,
      port: port,
      kill: Keyword.get(opts, :kill, &Pea.Shell.kill_group/1)
    }
  end

  defp forward(%{port: port, ref: ref, caller: caller} = state) do
    receive do
      {^port, {:data, bytes}} ->
        send(caller, {:pea_env, ref, {:data, bytes}})
        forward(state)

      {^port, {:exit_status, status}} ->
        send(caller, {:pea_env, ref, {:exit, status}})

      {:kill, from, tag} ->
        stop(state)
        send(caller, {:pea_env, ref, {:exit, :killed}})
        send(from, {tag, :killed})

      {:handoff, pid, from, tag} ->
        Process.demonitor(state.caller_monitor, [:flush])
        caller_monitor = Process.monitor(pid)
        send(from, {tag, :handed_off})
        forward(%{state | caller: pid, caller_monitor: caller_monitor})

      {:DOWN, monitor, :process, ^caller, _reason} when monitor == state.caller_monitor ->
        stop(state)
    end
  end

  defp stop(%{port: port, kill: kill}), do: Pea.Shell.kill(port, kill)
end
