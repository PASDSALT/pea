defmodule Pea.BackgroundTask.Context do
  @moduledoc """
  Execution context passed to `c:Pea.BackgroundTask.init/2`.

  `Pea.BackgroundTask.start/4` builds it from the tool's `Pea.Tool.Context`.

  ## Fields

    * `:session` - session server pid that owns the task.
    * `:session_id` - session id.
    * `:task_id` - the task's id (`"t"` followed by five base32 characters).
    * `:root` - root directory used to resolve relative paths.
    * `:tool_call_id` - id of the tool call that started the task, or `nil`.
    * `:env` - the session's `t:Pea.Env.t/0` for commands and file operations.
    * `:session_opts` - resolved session options (`:model`, `:root`, `:storage`,
      and `:retry`). Defaults to `[]`.
  """

  @enforce_keys [:session, :session_id, :task_id, :root]
  defstruct [
    :session,
    :session_id,
    :task_id,
    :root,
    :tool_call_id,
    :env,
    session_opts: []
  ]

  @type t :: %__MODULE__{
          session: pid(),
          session_id: String.t(),
          task_id: String.t(),
          root: Path.t(),
          tool_call_id: String.t() | nil,
          env: Pea.Env.t() | nil,
          session_opts: keyword()
        }
end
