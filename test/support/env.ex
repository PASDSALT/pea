defmodule Pea.Test.Env do
  @moduledoc false
  # An env that runs commands and files through Pea.Env.Local and tells `:test`
  # about each call. `refuse:` makes run/3 return that text.
  #
  #   env = Pea.Test.Env.new(root, test: self())
  #   env = Pea.Test.Env.new(root, refuse: "no holder")
  #   Pea.start_session(env: {Pea.Test.Env, test: self(), fail_start: "no bwrap"}, ...)

  @behaviour Pea.Env

  alias Pea.Env.Local

  @doc "Returns an env over `root`."
  @spec new(Path.t(), keyword()) :: Pea.Env.t()
  def new(root, opts \\ []) do
    {Local, local} = Local.env(root)
    {__MODULE__, %{local: local, opts: opts}}
  end

  @impl true
  def start(opts) do
    tell(opts, {:env_start, opts})

    case Keyword.fetch(opts, :fail_start) do
      {:ok, text} -> {:error, text}
      :error -> {:ok, %{local: elem(Local.env(opts[:root]), 1), opts: opts}}
    end
  end

  @impl true
  def run(%{local: local, opts: opts}, command, cwd) do
    tell(opts, {:env_run, command, cwd})

    case Keyword.fetch(opts, :refuse) do
      {:ok, text} -> {:error, text}
      :error -> Local.run(local, command, cwd)
    end
  end

  @impl true
  def kill(%{local: local, opts: opts}, handle) do
    tell(opts, {:env_kill, handle})
    Local.kill(local, handle)
  end

  @impl true
  def read(%{local: local, opts: opts}, path, max_bytes) do
    tell(opts, {:env_read, path, max_bytes})
    Local.read(local, path, max_bytes)
  end

  @impl true
  def write(%{local: local, opts: opts}, path, contents) do
    tell(opts, {:env_write, path})
    Local.write(local, path, contents)
  end

  @impl true
  def append(%{local: local, opts: opts}, path, contents) do
    tell(opts, {:env_append, path})
    Local.append(local, path, contents)
  end

  @impl true
  def stat(%{local: local, opts: opts}, path) do
    tell(opts, {:env_stat, path})
    Local.stat(local, path)
  end

  @impl true
  def root(%{local: local}), do: Local.root(local)

  @impl true
  def stop(%{opts: opts}) do
    tell(opts, :env_stop)
    :ok
  end

  defp tell(opts, message), do: if(test = opts[:test], do: send(test, message))
end
