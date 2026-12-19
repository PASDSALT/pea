defmodule Pea.Tool.Spill do
  @moduledoc false
  # Builds file paths for spilled tool output (`Pea.Shell.Output` and `Pea.Tool.Runner`).

  @default_dir "/tmp/pea"

  @doc """
  Returns the file path for a call, as `<name>-<session id>-<tool call id>.log` in `dir`.

  `dir` defaults to `#{inspect(@default_dir)}` when `nil`.
  """
  @spec path(Path.t() | nil, String.t(), String.t() | nil, String.t() | nil) :: Path.t()
  def path(dir, name, session_id, tool_call_id) do
    Path.join(dir || @default_dir, "#{slug(name)}-#{tag(session_id, tool_call_id)}.log")
  end

  @doc "Returns the default spill directory (`#{inspect(@default_dir)}`)."
  @spec default_dir() :: Path.t()
  def default_dir, do: @default_dir

  # Naming the file after the call means retries overwrite the same file.
  # Direct calls outside a session have no ids, so they get a random suffix.
  defp tag(nil, nil), do: Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
  defp tag(session_id, tool_call_id), do: "#{slug(session_id)}-#{slug(tool_call_id)}"

  defp slug(nil), do: "none"
  defp slug(id), do: String.replace(id, ~r/[^A-Za-z0-9_.-]/, "_")
end
