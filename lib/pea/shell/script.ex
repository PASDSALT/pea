defmodule Pea.Shell.Script do
  @moduledoc false
  # Writes a bash command to a temporary script in the env and returns a command
  # that runs and removes it. Keeping the script body out of the shell's arguments
  # prevents `pkill -f <pattern>` from matching the wrapper shell itself.
  # Falls back to the original command if the script file cannot be written.

  alias Pea.Env

  @dir "/tmp/pea"

  @spec wrap(Env.t(), String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def wrap(env, command, session_id, tool_call_id) when is_binary(command) do
    path =
      Path.join(
        @dir,
        "cmd-#{tag(session_id)}-#{tag(tool_call_id)}-#{System.unique_integer([:positive])}.sh"
      )

    case Env.write(env, path, command) do
      {:ok, _created} -> ~s(bash #{path}; s=$?; rm -f #{path}; exit $s)
      {:error, _reason} -> command
    end
  end

  defp tag(nil), do: "x"
  defp tag(id), do: String.replace(id, ~r/[^A-Za-z0-9_.-]/, "_")
end
