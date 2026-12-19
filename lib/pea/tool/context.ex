defmodule Pea.Tool.Context do
  @moduledoc """
  Execution context passed to `c:Pea.Tool.execute/2`.

      context = Pea.Tool.Context.new(root: "/app", tool_call_id: "call_1")
      Pea.Tool.run(Pea.Tool.Read, %{"path" => "mix.exs"}, context)

  ## Fields

    * `:root` - root directory used to resolve relative paths. `new/1` expands it
      and defaults it to `File.cwd!/0`.
    * `:session_id` - session id, or `nil` outside a session.
    * `:session` - session server pid, or `nil` outside a session.
    * `:tool_call_id` - id of the tool call being executed. Required by `Pea.Tool.run/3`.
    * `:progress` - pid that receives `progress/2` messages, or `nil`.
    * `:opts` - per-tool options from `Pea.Tool.opts/1`. Defaults to `[]`.
    * `:deadline` - monotonic time in milliseconds (`System.monotonic_time(:millisecond)`)
      when the tool call times out, or `nil` for no deadline.
    * `:caller` - `:model` or `:codemode`. `Pea.Tool.call/3` sets `:codemode`.
      Defaults to `:model`.
    * `:env` - the session's `t:Pea.Env.t/0` for commands and file operations.
      `new/1` defaults it to a `Pea.Env.Local` rooted at `:root`.
    * `:session_opts` - resolved session options (`:model`, `:root`, `:storage`,
      and `:retry`). Defaults to `[]`.
  """

  alias Pea.Env.Local

  @enforce_keys [:root]
  defstruct [
    :root,
    :session_id,
    :session,
    :tool_call_id,
    :progress,
    :deadline,
    :env,
    caller: :model,
    opts: [],
    session_opts: []
  ]

  @typedoc "Whether the tool was called directly by the model or from a codemode script."
  @type caller :: :model | :codemode

  @type t :: %__MODULE__{
          root: Path.t(),
          session_id: String.t() | nil,
          session: pid() | nil,
          tool_call_id: String.t() | nil,
          progress: pid() | nil,
          deadline: integer() | nil,
          caller: caller(),
          env: Pea.Env.t() | nil,
          opts: keyword(),
          session_opts: keyword()
        }

  @doc """
  Builds a context.

  ## Examples

      iex> Pea.Tool.Context.new(root: "/app/lib/..", tool_call_id: "call_1").root
      "/app"

      iex> Pea.Tool.Context.new(root: "/app").opts
      []

      iex> Pea.Tool.Context.new().root == File.cwd!()
      true

      iex> context = Pea.Tool.Context.new(root: "/app")
      iex> Pea.Env.root(context.env)
      "/app"
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    {root, opts} = Keyword.pop_lazy(opts, :root, &File.cwd!/0)
    context = struct!(%__MODULE__{root: Path.expand(root)}, opts)

    %{context | env: context.env || local(context)}
  end

  @doc """
  Returns `context.env`, or a `Pea.Env.Local` rooted at `context.root` when `env` is `nil`.
  """
  @spec env(t()) :: Pea.Env.t()
  def env(%__MODULE__{env: nil} = context), do: local(context)
  def env(%__MODULE__{env: env}), do: env

  defp local(%__MODULE__{root: root}), do: Local.env(root)

  @doc """
  Returns `key` from `context.opts`, or `default` if not present.

  ## Examples

      iex> Pea.Tool.Context.new(root: "/app", opts: [max_bytes: 10])
      ...> |> Pea.Tool.Context.opt(:max_bytes, 4096)
      10

      iex> Pea.Tool.Context.new(root: "/app")
      ...> |> Pea.Tool.Context.opt(:max_bytes, 4096)
      4096
  """
  @spec opt(t(), atom(), term()) :: term()
  def opt(%__MODULE__{opts: opts}, key, default) when is_atom(key) do
    Keyword.get(opts, key, default)
  end

  @doc """
  Sends `{:pea_tool, tool_call_id, payload}` to `progress` and returns `:ok`.

  ## Examples

      iex> context = Pea.Tool.Context.new(tool_call_id: "call_1", progress: self())
      iex> Pea.Tool.Context.progress(context, {:output, "compiling\\n"})
      :ok
      iex> receive do: (message -> message)
      {:pea_tool, "call_1", {:output, "compiling\\n"}}

  With no `progress` pid, nothing is sent:

      iex> Pea.Tool.Context.progress(Pea.Tool.Context.new(), {:output, "compiling\\n"})
      :ok
  """
  @spec progress(t(), term()) :: :ok
  def progress(%__MODULE__{progress: nil}, _payload), do: :ok

  def progress(%__MODULE__{progress: pid, tool_call_id: id}, payload) when is_pid(pid) do
    send(pid, {:pea_tool, id, payload})

    :ok
  end
end
