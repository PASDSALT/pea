defmodule Pea.Runtime.RegistryTest do
  use ExUnit.Case, async: true

  doctest Pea.Runtime.Registry

  @deadline 2_000

  describe "keys" do
    test "running?/1 answers for a session with a live process, and nothing else" do
      session_id = "running-#{System.unique_integer([:positive])}"
      other = "other-#{System.unique_integer([:positive])}"

      refute Pea.Runtime.Registry.running?(session_id)

      session = register(session_id)
      _task = register({other, "t1"})

      assert Pea.Runtime.Registry.running?(session_id)
      refute Pea.Runtime.Registry.running?(other)

      Task.shutdown(session, :brutal_kill)
      assert await(fn -> not Pea.Runtime.Registry.running?(session_id) end)
    end

    test "tasks/1 lists a session's background tasks in start order, and nothing else" do
      session_id = "tasks-#{System.unique_integer([:positive])}"
      other = "other-#{System.unique_integer([:positive])}"

      assert Pea.Runtime.Registry.tasks(session_id) == []

      _session = register(session_id)
      session_sup = register({:session, session_id})
      _tasks_sup = register({:background_tasks, session_id})
      t2 = register({session_id, "t2"}, 2)
      t10 = register({session_id, "t10"}, 1)
      _other = register({other, "t1"}, 0)

      assert Pea.Runtime.Registry.tasks(session_id) == [{"t10", t10.pid}, {"t2", t2.pid}]
      assert Pea.Runtime.Registry.whereis({:session, session_id}) == session_sup.pid
      assert Pea.Runtime.Registry.whereis({session_id, "t2"}) == t2.pid
      assert Pea.Runtime.Registry.id_of(t2.pid) == {session_id, "t2"}

      Task.shutdown(t2, :brutal_kill)

      assert await(fn -> Pea.Runtime.Registry.tasks(session_id) == [{"t10", t10.pid}] end)
    end

    test "whereis/1 and status/1 answer per key" do
      session_id = "keyed-#{System.unique_integer([:positive])}"
      session = register(session_id)

      assert Pea.Runtime.Registry.whereis(session_id) == session.pid
      assert Pea.Runtime.Registry.whereis("no-such-session") == nil
      assert Pea.Runtime.Registry.status(session_id) == :idle
      assert Pea.Runtime.Registry.status("no-such-session") == nil
      assert Pea.Runtime.Registry.id_of(session.pid) == session_id
    end
  end

  # A process registered under a key, standing in for a session or a task. A task's
  # value is its start order.
  defp register(key, value \\ :idle) do
    parent = self()

    task =
      Task.async(fn ->
        {:ok, _pid} = Registry.register(Pea.Runtime.Registry, key, value)
        send(parent, {:registered, key})
        Process.sleep(:infinity)
      end)

    receive do
      {:registered, ^key} -> task
    after
      @deadline -> flunk("nothing registered under #{inspect(key)}")
    end
  end

  defp await(fun, waited \\ 0)
  defp await(_fun, waited) when waited >= @deadline, do: false

  defp await(fun, waited) do
    if fun.() do
      true
    else
      Process.sleep(10)
      await(fun, waited + 10)
    end
  end
end
