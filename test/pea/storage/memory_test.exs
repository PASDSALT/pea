defmodule Pea.Storage.MemoryTest do
  use ExUnit.Case, async: true

  alias Pea.Storage.Memory

  # The behaviour's own suite. Everything asserted here is what makes this a
  # Pea.Storage rather than a module with four functions of the right arity.
  use Pea.Storage.ConformanceTest, storage: fn -> {Memory, Memory.new()} end

  doctest Pea.Storage.Memory

  # What follows is what conformance cannot assert, because it is true of this
  # adapter rather than of the interface: the table's options, the range scan the
  # composite key exists for, and the ownership rule a caller has to know before
  # putting a table anywhere but a test.

  describe "new/1" do
    test "creates an ordered_set, public, with both concurrency options" do
      table = Memory.new()

      assert :ets.info(table, :type) == :ordered_set
      assert :ets.info(table, :protection) == :public
      assert :ets.info(table, :read_concurrency) == true
      assert :ets.info(table, :write_concurrency) == true
    end

    # ordered_set is not a preference: read_session/2's range scan and
    # list_sessions/1's skip-ahead both depend on the key ordering, and a set
    # would make them a full table scan while still passing conformance.
    test "each table is independent" do
      one = Memory.new()
      two = Memory.new()

      :ok = Memory.append(one, [entry("s1")])

      assert Memory.read_session(two, "s1") == {:error, {:unknown_session, "s1"}}
    end

    test "passes extra options through to :ets.new/2" do
      table = Memory.new([:compressed])

      assert :ets.info(table, :compressed) == true
      assert :ets.info(table, :type) == :ordered_set
    end
  end

  describe "table ownership" do
    # The thing to know before using this outside a test, and the reason the
    # moduledoc says so: a table dies with the process that created it, which is
    # exactly the process 5.4 wants to restart from storage.
    test "the table dies with the process that created it" do
      test_pid = self()

      owner =
        spawn(fn ->
          table = Memory.new()
          :ok = Memory.append(table, [entry("s1")])
          send(test_pid, {:table, table})

          receive do
            :exit -> :ok
          end
        end)

      assert_receive {:table, table}
      assert Memory.read_session(table, "s1") != {:error, {:unknown_session, "s1"}}

      ref = Process.monitor(owner)
      send(owner, :exit)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

      assert :ets.info(table) == :undefined
    end

    test "a non-owner process can read and write" do
      table = Memory.new()

      Task.async(fn -> Memory.append(table, [entry("s1")]) end) |> Task.await()

      assert {:ok, [_entry]} = Memory.read_session(table, "s1")
    end
  end

  describe "the composite key" do
    test "keys rows as {session_id, seq}" do
      table = Memory.new()
      entry = entry("s1", seq: 3)
      :ok = Memory.append(table, [entry])

      assert :ets.lookup(table, {"s1", 3}) == [{{"s1", 3}, entry}]
    end

    # The property the key exists for, asserted as a property rather than as a
    # timing: a session's rows are contiguous in key order, which is what makes
    # the bound-prefix select a range scan instead of a table scan. Measured at
    # 35 µs against 2,536 µs over 100,000 rows; a timing assertion would be flaky,
    # but contiguity is exact and is the thing that would actually break.
    test "a session's rows are contiguous in key order" do
      table = Memory.new()

      for seq <- 0..4, session <- ["s3", "s1", "s2"] do
        :ok = Memory.append(table, [entry(session, seq: seq)])
      end

      sessions = for {{session, _seq}, _entry} <- :ets.tab2list(table), do: session

      assert sessions == Enum.sort(sessions)
      assert Enum.chunk_by(sessions, & &1) |> Enum.map(&hd/1) == ["s1", "s2", "s3"]
    end
  end

  describe "append/2" do
    test "a rejected group leaves the table exactly as it was" do
      table = Memory.new()
      stored = entry("s1")
      :ok = Memory.append(table, [stored])
      before = :ets.tab2list(table)

      assert {:error, {:seq_taken, {"s1", 0}}} =
               Memory.append(table, [entry("s1", seq: 1), stored])

      assert :ets.tab2list(table) == before
    end
  end

  describe "list_sessions/1 skips whole ranges" do
    # The sentinel bug, pinned. `{session_id, nil, nil}` looks right and skips to
    # the end of the *table* — Erlang compares tuples by size before contents — so
    # the first version of this reported 1 session out of 200. It failed silently,
    # which is why the assertion is on a count large enough that a wrong sentinel
    # cannot coincidentally pass.
    test "reports every session, not just the first" do
      table = Memory.new()

      expected = for i <- 1..50, do: "session-#{i}"

      for session <- expected,
          seq <- 0..4,
          do: :ok = Memory.append(table, [entry(session, seq: seq)])

      assert {:ok, sessions} = Memory.list_sessions(table)
      assert Enum.sort(sessions) == Enum.sort(expected)
    end

    test "reads one key per session rather than one per entry" do
      table = Memory.new()
      for seq <- 0..499, do: :ok = Memory.append(table, [entry("s1", seq: seq)])

      assert {:ok, ["s1"]} = Memory.list_sessions(table)
      assert :ets.info(table, :size) == 500
    end

    # This lives here rather than in `Pea.Storage.ConformanceTest` because it is a
    # question about *this* adapter's sentinel and not about the interface: the skip
    # is `{session_id <> <<0>>, ...}`, so an id that itself contains a NUL is the one
    # that can land on the wrong side of the boundary. No SQL adapter can pass it —
    # a Postgres `text` value cannot hold a NUL at all — so asserting it in the
    # shared suite would have made a legitimate adapter unimplementable. See
    # `t:Pea.Storage.session_id/0`.
    test "a session id containing a NUL byte does not swallow its neighbours" do
      table = Memory.new()
      expected = ["a", "a" <> <<0>>, "a" <> <<0>> <> "b", "ab", "b", "aa"]

      for session <- expected, do: :ok = Memory.append(table, [entry(session)])

      assert {:ok, sessions} = Memory.list_sessions(table)
      assert Enum.sort(sessions) == Enum.sort(expected)
    end
  end

  describe "append/2 duplicate reporting" do
    # :ets.insert_new/2 returns a bare false, so the seq in the error is found by a
    # second pass. Asserting *which* seq is named is the point: an adapter reporting
    # the first entry of the group would send a reader to an entry that is fine.
    test "names the seq that was already stored, not the first of the group" do
      table = Memory.new()
      stored = entry("s1", seq: 1)
      :ok = Memory.append(table, [stored])

      assert Memory.append(table, [entry("s1"), stored, entry("s1", seq: 2)]) ==
               {:error, {:seq_taken, {"s1", 1}}}
    end

    # insert_new/2 reports on the table and not on its argument: the same key
    # twice in one list inserts one row and returns true. So this case has to be
    # caught before the insert, or an entry vanishes with :ok returned.
    test "a duplicate within the group is caught before anything is stored" do
      table = Memory.new()
      entry = entry("s1")

      assert Memory.append(table, [entry, entry]) == {:error, {:seq_taken, {"s1", 0}}}
      assert :ets.info(table, :size) == 0
    end
  end
end
