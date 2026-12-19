defmodule Pea.Shell do
  @moduledoc """
  Kills and drains command ports, and decodes their output.

  `kill/2` kills a port's process group and reaps the port (used by
  `Pea.Env.Port` and `Pea.Codemode.Client`). `decode/1` decodes raw port bytes
  into UTF-8 text.

      port = Port.open({:spawn_executable, "/bin/bash"}, [:binary, :exit_status, args: ["-c", "sleep 30"]])
      :ok = Pea.Shell.kill(port)

  ## Output

  Port reads are raw bytes. `decode/1` returns the valid UTF-8 text and holds
  back any incomplete multi-byte character at the end of a chunk.

      iex> Pea.Shell.decode(<<"a", 0xE6, 0x97>>)
      {"a", <<0xE6, 0x97>>, 0}
      iex> Pea.Shell.decode(<<0xE6, 0x97, 0xA5>>)
      {"日", "", 0}
  """

  # Time between sending SIGKILL and closing the port, in ms.
  @grace 1_000

  @replacement "�"

  @doc """
  Kills a port's command and process group, and reaps the port.

  Waits up to `grace/0` ms for the exit status, then closes the port. Output
  received after the call begins is discarded. Returns `:ok` for a port that has
  already exited.

  `signal` is a function of the command's OS pid that signals it. Defaults to
  `&kill_group/1`.
  """
  @spec kill(port(), (non_neg_integer() -> term())) :: :ok
  def kill(port, signal \\ &kill_group/1) when is_port(port) and is_function(signal, 1) do
    case os_pid(port) do
      nil -> :ok
      os_pid -> outside(fn -> signal.(os_pid) end)
    end

    reap(port)
  end

  @doc """
  Sends `SIGKILL` to the process group led by `os_pid`, or to `os_pid` alone if
  it is not a process group leader.
  """
  @spec kill_group(non_neg_integer()) :: :ok
  def kill_group(os_pid) when is_integer(os_pid) do
    target = if group_leader?(os_pid), do: "-#{os_pid}", else: to_string(os_pid)
    _ = System.cmd("kill", ["-KILL", "--", target], stderr_to_stdout: true)

    :ok
  end

  @doc """
  Consumes the port's `{:EXIT, port, _}` message after its exit status.

  Waits up to `grace/0` ms. Returns `:ok` immediately when the calling process
  does not trap exits.
  """
  @spec drain(port()) :: :ok
  def drain(port) when is_port(port) do
    if trapping?() do
      receive do
        {:EXIT, ^port, _reason} -> :ok
      after
        @grace -> :ok
      end
    else
      :ok
    end
  end

  @doc """
  Returns how long `kill/2` and `drain/1` wait for the port, in milliseconds.
  """
  @spec grace() :: pos_integer()
  def grace, do: @grace

  @doc """
  Decodes `bytes` as UTF-8.

  Returns `{text, incomplete, replaced_count}`, where `incomplete` holds any
  trailing bytes of an unfinished UTF-8 sequence and `replaced_count` is the
  number of invalid bytes replaced with `replacement/0`.

  ## Examples

      iex> Pea.Shell.decode("hi")
      {"hi", "", 0}

      iex> Pea.Shell.decode(<<"a", 0xE6, 0x97>>)
      {"a", <<0xE6, 0x97>>, 0}

      iex> Pea.Shell.decode(<<"a", 0x80, "b">>)
      {"a�b", "", 1}
  """
  @spec decode(binary()) :: {String.t(), binary(), non_neg_integer()}
  def decode(bytes) when is_binary(bytes), do: decode(bytes, 0)

  @doc """
  Returns `"�"`, the replacement for a byte that is not valid UTF-8.
  """
  @spec replacement() :: String.t()
  def replacement, do: @replacement

  defp decode(bytes, replaced) do
    case :unicode.characters_to_binary(bytes) do
      valid when is_binary(valid) ->
        {valid, "", replaced}

      {:incomplete, decoded, rest} ->
        {decoded, rest, replaced}

      {:error, decoded, rest} ->
        <<_bad, tail::binary>> = rest
        {more, held, replaced} = decode(tail, replaced + 1)

        {IO.iodata_to_binary([decoded, @replacement, more]), held, replaced}
    end
  end

  # Run in an unlinked process so `System.cmd/3` does not leave an
  # `{:EXIT, port, :normal}` message in a caller that traps exits.
  defp outside(fun) do
    {pid, monitor} = spawn_monitor(fun)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  defp group_leader?(os_pid) do
    case System.cmd("ps", ["-o", "pgid=", "-p", to_string(os_pid)], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out) == to_string(os_pid)
      _ -> false
    end
  end

  defp reap(port) do
    receive do
      {^port, {:data, _bytes}} -> reap(port)
      {^port, {:exit_status, _status}} -> drain(port)
    after
      patience(port) ->
        if Port.info(port), do: Port.close(port)

        :ok
    end
  end

  defp patience(port), do: if(Port.info(port), do: @grace, else: 0)

  defp trapping? do
    {:trap_exit, trapping?} = Process.info(self(), :trap_exit)

    trapping?
  end
end
