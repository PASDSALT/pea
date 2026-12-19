defmodule Pea.Codemode.Runtime do
  @moduledoc """
  Behaviour for a codemode JavaScript runtime executable.

  A runtime is an executable that evaluates JavaScript in a sandbox and speaks
  [runtime protocol v1](codemode-runtime-protocol.md) over stdin and stdout.
  `Pea.Codemode.Client` starts it using the `{executable, args}` returned by
  `c:command/1`.

      defmodule MyRuntime do
        @behaviour Pea.Codemode.Runtime

        @impl true
        def command(opts) do
          executable = Keyword.get(opts, :executable, "/usr/local/bin/my-runtime")

          if File.exists?(executable) do
            {:ok, {executable, ["--memory-mb", to_string(opts[:memory_mb])]}}
          else
            {:error, "my-runtime not found at \#{executable}"}
          end
        end
      end

      MyRuntime.command(timeout_ms: 1_000, memory_mb: 64)
      #=> {:ok, {"/usr/local/bin/my-runtime", ["--memory-mb", "64"]}}

  See [How to implement a codemode runtime](how-to-implement-a-codemode-runtime.md)
  and `Pea.Codemode.ConformanceTest`.
  """

  @doc """
  Returns the executable and arguments to start the codemode runtime.

  `opts` contains the runtime's options merged with `:timeout_ms` and
  `:memory_mb` from `Pea.Codemode.Client.start/2`. Returns `{:error, message}`
  when the runtime cannot be started (for example, when the executable is missing).
  """
  @callback command(opts :: keyword()) ::
              {:ok, {executable :: Path.t(), args :: [String.t()]}} | {:error, String.t()}
end
