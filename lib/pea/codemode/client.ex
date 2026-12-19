defmodule Pea.Codemode.Client do
  @default_timeout_ms 1_000
  @default_memory_mb 64

  @moduledoc """
  Starts a codemode runtime and sends it requests.

  The runtime runs as an OS process owned by the calling process and speaks
  [runtime protocol v1](codemode-runtime-protocol.md) over stdin and stdout.

      {:ok, client} = Pea.Codemode.Client.start(Pea.Codemode.QuickJS)
      client.engine
      # => "quickjs-ng v0.17.0"

      Pea.Codemode.Client.call(client, "start", %{"code" => "console.log(1 + 1)"})
      # => {:ok, [%{"output" => %{"text" => "2"}}, %{"done" => %{"ok" => true, ...}}]}

      Pea.Codemode.Client.stop(client)

  ## Results

  `start/2` and `call/3` return the runtime's response as a tagged tuple.

      {:ok, json}     # the request succeeded
      {:error, text}  # the request failed and the runtime is still running
      {:trap, text}   # the runtime is dead

  A runtime that exits, writes a line that is not a response, or does not
  respond within `:timeout_ms` plus 1000 ms is a trap. The client kills the
  runtime after every trap.
  """

  alias Pea.Shell

  @protocol 1

  # milliseconds past :timeout_ms before the client gives up on a response
  @grace 1_000

  # bytes per line the port delivers at once; longer lines arrive in pieces
  @line 65_536

  @prelude_path Path.expand("../../../priv/codemode/prelude.js", __DIR__)
  @external_resource @prelude_path
  @prelude File.read!(@prelude_path)

  @enforce_keys [:port, :engine, :timeout_ms]
  defstruct @enforce_keys

  @typedoc """
  A running codemode runtime. `:engine` is the name and version from its `init`
  response.
  """
  @type t :: %__MODULE__{port: port(), engine: String.t(), timeout_ms: non_neg_integer()}

  @typedoc """
  A module that implements `Pea.Codemode.Runtime`, or that module and the
  options its `c:Pea.Codemode.Runtime.command/1` takes.
  """
  @type runtime :: module() | {module(), keyword()}

  @typedoc """
  A codemode runtime response. `:error` leaves the runtime running. `:trap`
  means it is dead.
  """
  @type result(value) :: {:ok, value} | {:error, String.t()} | {:trap, String.t()}

  @doc """
  Starts the codemode runtime and sends it `init`.

  Returns `{:error, text}` when the runtime cannot be started, rejects `init`,
  or speaks a protocol other than 1. Returns `{:trap, text}` when the prelude
  fails to load.

  ## Options

    * `:prelude` - the JavaScript source sent at `init`. Defaults to
      `priv/codemode/prelude.js`.
    * `:timeout_ms` - milliseconds the runtime allows each request. Defaults to
      `#{@default_timeout_ms}`.
    * `:memory_mb` - megabytes the runtime allows the VM. Defaults to
      `#{@default_memory_mb}`.

  ## Examples

      {:ok, client} = Pea.Codemode.Client.start({MyRuntime, executable: "/opt/my-runtime"},
        timeout_ms: 5_000,
        memory_mb: 128
      )
  """
  @spec start(runtime(), keyword()) :: result(t())
  def start(runtime, opts \\ []) do
    {module, runtime_opts} = split(runtime)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    memory_mb = Keyword.get(opts, :memory_mb, @default_memory_mb)

    init = %{
      "prelude" => Keyword.get(opts, :prelude, @prelude),
      "timeout_ms" => timeout_ms,
      "memory_mb" => memory_mb
    }

    # A codemode runtime that sets its limits at startup reads them from its options.
    runtime_opts = Keyword.merge(runtime_opts, timeout_ms: timeout_ms, memory_mb: memory_mb)

    with {:ok, {executable, args}} <- module.command(runtime_opts),
         {:ok, port} <- open(executable, args) do
      port
      |> request(%{"init" => init}, timeout_ms)
      |> started(port, timeout_ms)
    end
  end

  @doc """
  Calls the prelude method `method` with `arg`.

  `arg` is any term `JSON.encode!/1` takes. Returns the value the prelude's
  `flush()` returned.

      Pea.Codemode.Client.call(client, "settle", %{"id" => 1, "ok" => true, "payload" => "hi"})
      # => {:ok, [%{"done" => %{"ok" => true, "value" => "hi"}}]}
  """
  @spec call(t(), String.t(), term()) :: result(term())
  def call(%__MODULE__{port: port, timeout_ms: timeout_ms}, method, arg) when is_binary(method) do
    request(port, %{"call" => %{"method" => method, "arg" => arg}}, timeout_ms)
  end

  @doc """
  Closes the codemode runtime's stdin and its port.

  The codemode runtime exits when its stdin closes. Returns `:ok` for a codemode
  runtime that has already exited.
  """
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{port: port}) do
    if Port.info(port), do: Port.close(port)

    :ok
  end

  defp split({module, opts}) when is_atom(module) and is_list(opts), do: {module, opts}
  defp split(module) when is_atom(module), do: {module, []}

  defp open(executable, args) do
    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :exit_status,
       args: args,
       line: @line
     ])}
  rescue
    error in ErlangError ->
      {:error, "can't start codemode runtime #{executable}: #{inspect(error.original)}"}
  end

  defp started({:ok, %{"protocol" => @protocol, "engine" => engine}}, port, timeout_ms)
       when is_binary(engine) do
    {:ok, %__MODULE__{port: port, engine: engine, timeout_ms: timeout_ms}}
  end

  defp started({:ok, info}, port, _timeout_ms) do
    Shell.kill(port)
    {:error, "codemode runtime doesn't speak protocol #{@protocol}: #{JSON.encode!(info)}"}
  end

  defp started({:error, _text} = error, port, _timeout_ms) do
    Shell.kill(port)
    error
  end

  defp started({:trap, _text} = trap, _port, _timeout_ms), do: trap

  defp request(port, request, timeout_ms) do
    line = [JSON.encode!(request), ?\n]

    if send_line(port, line) do
      port |> receive_line(timeout_ms + @grace, []) |> response(port)
    else
      # A codemode runtime that exited since the last request left its exit status behind.
      case receive_line(port, 0, []) do
        :timeout -> {:trap, "codemode runtime is not running"}
        received -> response(received, port)
      end
    end
  end

  defp send_line(port, line) do
    Port.command(port, line)
  rescue
    ArgumentError -> false
  end

  defp receive_line(port, wait, acc) do
    receive do
      {^port, {:data, {:noeol, chunk}}} -> receive_line(port, wait, [acc | chunk])
      {^port, {:data, {:eol, chunk}}} -> {:line, IO.iodata_to_binary([acc | chunk])}
      {^port, {:exit_status, status}} -> {:exit, status}
    after
      wait -> :timeout
    end
  end

  defp response({:line, line}, port) do
    case JSON.decode(line) do
      {:ok, %{"ok" => value}} -> {:ok, value}
      {:ok, %{"error" => text}} when is_binary(text) -> {:error, text}
      {:ok, %{"trap" => text}} when is_binary(text) -> trap(port, text)
      _ -> trap(port, "codemode runtime wrote an invalid response: #{line}")
    end
  end

  defp response({:exit, status}, port),
    do: trap(port, "codemode runtime exited with status #{status}")

  defp response(:timeout, port), do: trap(port, "codemode runtime did not respond")

  defp trap(port, text) do
    Shell.kill(port)
    {:trap, text}
  end
end
