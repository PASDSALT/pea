defmodule Pea.EnvTest do
  use ExUnit.Case, async: true

  alias Pea.Env

  doctest Pea.Env

  defmodule Recorder do
    @behaviour Pea.Env

    @impl true
    def start(opts) do
      send(opts[:test], {:started, opts})
      if opts[:fail], do: {:error, "no"}, else: {:ok, %{test: opts[:test], root: opts[:root]}}
    end

    @impl true
    def run(state, command, cwd) do
      ref = make_ref()
      send(state.test, {:run, command, cwd})
      send(self(), {:pea_env, ref, {:data, "out"}})
      send(self(), {:pea_env, ref, {:exit, if(command =~ "fail", do: 2, else: 0)}})
      {:ok, ref, nil}
    end

    @impl true
    def kill(_state, _handle), do: :ok

    @impl true
    def read(state, path, max_bytes) do
      send(state.test, {:read, path, max_bytes})
      {:ok, ""}
    end

    @impl true
    def write(state, path, _contents) do
      send(state.test, {:write, path})
      {:ok, :created}
    end

    @impl true
    def append(state, path, _contents) do
      send(state.test, {:append, path})
      :ok
    end

    @impl true
    def stat(state, path) do
      send(state.test, {:stat, path})
      {:error, :enoent}
    end

    @impl true
    def root(state), do: state.root

    @impl true
    def stop(state) do
      send(state.test, :stopped)
      :ok
    end
  end

  @base [root: "/app", session_id: "s1"]

  test "start/2 passes base and driver options, without :setup" do
    {:ok, env} = Env.start({Recorder, test: self(), image: "dev"}, @base)

    assert_received {:started, opts}
    assert Enum.sort(opts) == Enum.sort(@base ++ [test: self(), image: "dev"])
    assert {Recorder, %{}} = env
  end

  test "start/2 takes a bare module" do
    defmodule Bare do
      def start(opts), do: {:ok, opts}
    end

    assert Env.start(Bare, @base) == {:ok, {Bare, @base}}
  end

  test "start/2 returns the driver's error" do
    assert Env.start({Recorder, test: self(), fail: true}, @base) == {:error, "no"}
  end

  test "start/2 runs setup once in the root" do
    {:ok, _env} = Env.start({Recorder, test: self(), setup: "make"}, @base)

    assert_received {:run, "make", "/app"}
    refute_received {:run, _, _}
    refute_received :stopped
  end

  test "a failing setup stops the env and returns its output" do
    assert Env.start({Recorder, test: self(), setup: "fail"}, @base) ==
             {:error, "setup exited 2: out"}

    assert_received :stopped
  end

  test "paths are expanded against the root" do
    {:ok, env} = Env.start({Recorder, test: self()}, @base)

    Env.run(env, "true", "sub")
    Env.read(env, "a.txt", 10)
    Env.write(env, "../b.txt", "x")
    Env.append(env, "log", "x")
    Env.stat(env, "/etc/hosts")

    assert_received {:run, "true", "/app/sub"}
    assert_received {:read, "/app/a.txt", 10}
    assert_received {:write, "/b.txt"}
    assert_received {:append, "/app/log"}
    assert_received {:stat, "/etc/hosts"}
  end
end
