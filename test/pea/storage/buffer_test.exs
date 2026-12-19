defmodule Pea.Storage.BufferTest.Backend do
  @moduledoc """
  A `Pea.Storage` backed by an ETS table, with the refusal a test asks for.

  `Pea.Storage.Memory` on its own cannot fail, and the writer's whole error policy
  is about the two answers a real backend gives: a taken seq from a write whose
  reply was lost, and a driver that said no. Both are set per store, at runtime, so
  one test can make a backend fail and then let it recover.
  """

  @behaviour Pea.Storage

  alias Pea.Storage.Memory

  @typedoc false
  @type t :: %{table: :ets.table(), flags: :ets.table()}

  @doc "Creates a backend, owned by the calling process."
  @spec new() :: t()
  def new do
    %{table: Memory.new(), flags: :ets.new(:backend_flags, [:set, :public])}
  end

  @doc "Makes the next appends fail with `reason` until `recover/1`."
  @spec refuse(t(), term()) :: :ok
  def refuse(store, reason) do
    :ets.insert(store.flags, {:refuse, reason})

    :ok
  end

  @doc "Lets appends through again."
  @spec recover(t()) :: :ok
  def recover(store) do
    :ets.delete(store.flags, :refuse)

    :ok
  end

  @doc "Counts the appends this backend has been asked to make."
  @spec appends(t()) :: non_neg_integer()
  def appends(store) do
    :ets.update_counter(store.flags, :appends, {2, 0}, {:appends, 0})
  end

  @impl Pea.Storage
  def append(store, entries) do
    :ets.update_counter(store.flags, :appends, {2, 1}, {:appends, 0})

    case :ets.lookup(store.flags, :refuse) do
      [{:refuse, reason}] ->
        {:error, reason}

      [] ->
        result = Memory.append(store.table, entries)

        case :ets.lookup(store.flags, :after_commit) do
          [{:after_commit, parent}] ->
            send(parent, {:committed, self()})
            receive do: (:release -> :ok)

          [] ->
            :ok
        end

        result
    end
  end

  @impl Pea.Storage
  def read_session(store, session_id), do: Memory.read_session(store.table, session_id)

  @impl Pea.Storage
  def list_sessions(store), do: Memory.list_sessions(store.table)

  @impl Pea.Storage
  def delete_session(store, session_id), do: Memory.delete_session(store.table, session_id)
end

defmodule Pea.Storage.BufferTest.Start do
  @moduledoc """
  Starting a buffer and a backend under the test supervisor, each with its own name.

  A backend's tables belong to a supervised agent, not to the test process. `ExUnit`
  stops supervised children in reverse order, so a backend started in `setup` is
  still there for the flush a stopping buffer makes on its way out.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Pea.Storage.Buffer
  alias Pea.Storage.BufferTest.Backend

  @doc "A supervised buffer and the storage pair naming it."
  @spec buffer(keyword()) :: Pea.Storage.t()
  def buffer(opts) do
    name = :"buffer-#{System.unique_integer([:positive])}"
    start_supervised!({Buffer, Keyword.put(opts, :name, name)})

    {Buffer, name}
  end

  @doc "A backend whose tables outlive the test process."
  @spec backend() :: Backend.t()
  def backend do
    id = {Backend, System.unique_integer([:positive])}
    pid = start_supervised!(%{id: id, start: {Agent, :start_link, [&Backend.new/0]}})

    Agent.get(pid, & &1)
  end
end

defmodule Pea.Storage.BufferConformanceTest do
  use ExUnit.Case, async: true

  import Pea.Storage.BufferTest.Start

  # No backend, which is the default store's own configuration.
  use Pea.Storage.ConformanceTest, storage: fn -> buffer(ttl: :infinity) end
end

defmodule Pea.Storage.BufferBatchedConformanceTest do
  use ExUnit.Case, async: true

  import Pea.Storage.BufferTest.Start

  alias Pea.Storage.BufferTest.Backend

  # Batched over a backend, with both flush triggers out of reach: conformance asserts
  # what a caller reads back, and a buffer has to answer from ETS before the writer has
  # run. `Pea.Storage.BufferTest` is where the flush itself is asserted.
  use Pea.Storage.ConformanceTest,
    storage: fn ->
      buffer(
        storage: {Backend, backend()},
        flush: [every: 1_000, or_after: 60_000],
        ttl: :infinity
      )
    end
end

defmodule Pea.Storage.BufferSyncConformanceTest do
  use ExUnit.Case, async: true

  import Pea.Storage.BufferTest.Start

  alias Pea.Storage.BufferTest.Backend

  use Pea.Storage.ConformanceTest,
    storage: fn -> buffer(storage: {Backend, backend()}, flush: :sync, ttl: :infinity) end
end

defmodule Pea.Storage.BufferTest do
  use ExUnit.Case, async: true

  import Pea.Storage.BufferTest.Start
  import Pea.Storage.ConformanceTest, only: [entry: 1, entry: 2]

  alias Pea.Storage
  alias Pea.Storage.Buffer
  alias Pea.Storage.BufferTest.Backend
  alias Pea.Storage.Memory

  doctest Pea.Storage.Buffer

  @deadline 2_000

  setup do
    store = backend()

    {:ok, backend: {Backend, store}, store: store}
  end

  describe "cache consistency" do
    for flush <- [:sync, [every: 1_000, or_after: 60_000]] do
      test "cold append preserves backend history with #{inspect(flush)}", ctx do
        {Buffer, name} = buffer = buffer(storage: ctx.backend, flush: unquote(flush))
        first = entry("s1")
        second = entry("s1", seq: 1)
        :ok = Storage.append(ctx.backend, first)
        :ok = Storage.append(buffer, second)

        assert Storage.read_session(buffer, "s1") == {:ok, [first, second]}
        assert Storage.read_session(buffer, "s1") == {:ok, [first, second]}
        assert Buffer.flush(name) == :ok
        assert Storage.read_session(ctx.backend, "s1") == {:ok, [first, second]}
      end
    end

    test "fill merges overlapping rows individually", ctx do
      buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])
      entries = [entry("s1"), entry("s1", seq: 1), entry("s1", seq: 2)]
      :ok = Storage.append(ctx.backend, entries)
      :ok = Storage.append(buffer, Enum.at(entries, 1))

      assert Storage.read_session(buffer, "s1") == {:ok, entries}
    end

    test "read-through waits for a sync commit to publish its cache rows", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync, ttl: :infinity)
      :ets.insert(ctx.store.flags, {:after_commit, self()})
      record = entry("s1")
      append = Task.async(fn -> Storage.append(buffer, record) end)
      assert_receive {:committed, caller}
      read = Task.async(fn -> Storage.read_session(buffer, "s1") end)
      assert Task.yield(read, 30) == nil
      send(caller, :release)

      assert Task.await(append) == :ok
      assert Task.await(read) == {:ok, [record]}
    end

    test "sweep rechecks stale eligibility after an in-flight append", ctx do
      {Buffer, name} = buffer = buffer(storage: ctx.backend, flush: :sync, ttl: 60_000)
      first = entry("s1")
      second = entry("s1", seq: 1)
      :ok = Storage.append(buffer, first)
      :ets.insert(:"#{name}.Touched", {"s1", System.monotonic_time(:millisecond) - 120_000})
      :ets.insert(ctx.store.flags, {:after_commit, self()})
      append = Task.async(fn -> Storage.append(buffer, second) end)
      assert_receive {:committed, caller}

      # The writer reaches the session lock with a stale candidate while append
      # holds that lock across backend commit and cache publication.
      writer = Process.whereis(name)
      :erlang.trace_pattern({Pea.Storage.Buffer.Lock, :sessions, 3}, true, [:local])
      :erlang.trace(writer, true, [:call])

      try do
        send(writer, :sweep)

        assert_receive {:trace, ^writer, :call,
                        {Pea.Storage.Buffer.Lock, :sessions, [_, ["s1"], _]}}

        send(caller, :release)
        assert Task.await(append) == :ok
        :sys.get_state(writer)
        assert Memory.read_session(:"#{name}.Entries", "s1") == {:ok, [first, second]}
      after
        :erlang.trace(writer, false, [:call])
        :erlang.trace_pattern({Pea.Storage.Buffer.Lock, :sessions, 3}, false, [:local])
        send(caller, :release)
      end
    end

    test "flush retains a pending key whose payload is missing", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(buffer, entry("s1"))
      :ets.delete(:"#{name}.Entries", {"s1", 0})

      assert Buffer.flush(name) ==
               {:error, {:storage_failure, {:missing_buffer_entry, {"s1", 0}}}}

      assert pending(name) == 1
    end
  end

  describe "options" do
    test "refuses a key that is not a buffer's" do
      assert_raise ArgumentError, ~r/\[:batch\] are not a buffer's options/, fn ->
        Buffer.start_link(name: :buffer_bad_key, batch: 10)
      end
    end

    test "refuses :flush with nothing to flush to" do
      assert_raise ArgumentError, ~r/:flush takes a :storage/, fn ->
        Buffer.start_link(name: :buffer_no_backend, flush: [every: 1, or_after: 1])
      end
    end

    test "refuses a :flush count that is not a positive integer", ctx do
      assert_raise FunctionClauseError, fn ->
        Buffer.start_link(
          name: :buffer_bad_flush,
          storage: ctx.backend,
          flush: [every: 0, or_after: 10]
        )
      end
    end

    test "refuses a :flush missing one of its two counts", ctx do
      assert_raise KeyError, fn ->
        Buffer.start_link(name: :buffer_half_flush, storage: ctx.backend, flush: [every: 10])
      end
    end

    test "refuses a :ttl that is not milliseconds or :infinity" do
      assert_raise FunctionClauseError, fn ->
        Buffer.start_link(name: :buffer_bad_ttl, ttl: :forever)
      end
    end

    test "takes a name and nothing else" do
      buffer = buffer([])

      assert Storage.list_sessions(buffer) == {:ok, []}
    end
  end

  describe "flushing" do
    test "an append reaches ETS before the backend has it", ctx do
      buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])
      entry = entry("s1")

      assert Storage.append(buffer, entry) == :ok
      assert Storage.read_session(buffer, "s1") == {:ok, [entry]}
      assert Storage.read_session(ctx.backend, "s1") == {:error, {:unknown_session, "s1"}}
    end

    test "flush/1 empties the queue and the backend holds the entries", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      entries = for seq <- 0..4, do: entry("s1", seq: seq)

      assert Storage.append(buffer, entries) == :ok
      assert Buffer.flush(name) == :ok

      assert {:ok, stored} = Storage.read_session(ctx.backend, "s1")
      assert stored == entries
      assert pending(name) == 0
    end

    test "reaching :every flushes without being asked", ctx do
      {Buffer, name} = buffer = buffer(storage: ctx.backend, flush: [every: 3, or_after: 60_000])

      assert Storage.append(buffer, [entry("s1"), entry("s1", seq: 1), entry("s1", seq: 2)]) ==
               :ok

      assert await_pending(name, 0)
      assert {:ok, stored} = Storage.read_session(ctx.backend, "s1")
      assert length(stored) == 3
    end

    test "the timer flushes a queue that never reaches :every", ctx do
      {Buffer, name} = buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 20])

      assert Storage.append(buffer, entry("s1")) == :ok

      assert await_pending(name, 0)
      assert {:ok, [_entry]} = Storage.read_session(ctx.backend, "s1")
    end

    test "one flush carries entries from several sessions", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      before = Backend.appends(ctx.store)

      assert Storage.append(buffer, [entry("s1"), entry("s2"), entry("s3")]) == :ok
      assert Buffer.flush(name) == :ok

      assert Backend.appends(ctx.store) - before == 1
      assert {:ok, sessions} = Storage.list_sessions(ctx.backend)
      assert Enum.sort(sessions) == ["s1", "s2", "s3"]
    end

    test "flush/1 on a buffer with no backend is :ok" do
      {Buffer, name} = buffer = buffer([])

      assert Storage.append(buffer, entry("s1")) == :ok
      assert Buffer.flush(name) == :ok
    end

    test "sync appends to the backend on the calling process", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)
      entry = entry("s1")

      assert Storage.append(buffer, entry) == :ok
      assert Storage.read_session(ctx.backend, "s1") == {:ok, [entry]}
    end

    test "a sync append the backend refuses stores nothing in ETS", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)
      :ok = Backend.refuse(ctx.store, {:storage_failure, :down})

      assert Storage.append(buffer, entry("s1")) == {:error, {:storage_failure, :down}}
      assert Storage.read_session(buffer, "s1") == {:error, {:unknown_session, "s1"}}
    end
  end

  describe "a backend that refuses a flush" do
    test "keeps the queue, and the next flush clears it", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      entries = for seq <- 0..2, do: entry("s1", seq: seq)
      :ok = Storage.append(buffer, entries)
      :ok = Backend.refuse(ctx.store, {:storage_failure, :down})

      assert Buffer.flush(name) == {:error, {:storage_failure, :down}}
      assert pending(name) == 3
      # The whole point of keeping them: nothing was lost, and a caller still reads
      # every entry back while the backend is down.
      assert {:ok, buffered} = Storage.read_session(buffer, "s1")
      assert buffered == entries

      :ok = Backend.recover(ctx.store)

      assert Buffer.flush(name) == :ok
      assert pending(name) == 0
      assert {:ok, stored} = Storage.read_session(ctx.backend, "s1")
      assert stored == entries
    end

    test "a seq the backend holds with the same entry counts as written", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      [first, second] = entries = [entry("s1"), entry("s1", seq: 1)]
      # The lost-reply case: the backend took this entry and its answer never arrived,
      # so the entry is queued and the backend refuses its seq as taken.
      :ok = Storage.append(ctx.backend, first)
      :ok = Storage.append(buffer, entries)

      assert Buffer.flush(name) == :ok
      assert pending(name) == 0

      assert {:ok, stored} = Storage.read_session(ctx.backend, "s1")
      assert stored == [first, second]
    end

    test "a seq the backend holds with another entry stops the flush", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(ctx.backend, entry("s1", text: "another writer"))
      :ok = Storage.append(buffer, entry("s1"))

      assert Buffer.flush(name) == {:error, {:seq_taken, {"s1", 0}}}
      assert pending(name) == 1
    end

    test "a taken seq the batch does not hold stops the flush", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(buffer, entry("s1"))
      :ok = Backend.refuse(ctx.store, {:seq_taken, {"s1", 7}})

      assert Buffer.flush(name) == {:error, {:seq_taken, {"s1", 7}}}
      assert pending(name) == 1
    end
  end

  describe "reading through to the backend" do
    test "a session absent from ETS is read from the backend", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)
      entry = entry("s1")
      :ok = Storage.append(ctx.backend, entry)

      assert Storage.read_session(buffer, "s1") == {:ok, [entry]}
    end

    test "the read fills ETS, so the next one costs no backend call", ctx do
      {Buffer, name} = buffer = buffer(storage: ctx.backend, flush: :sync)
      :ok = Storage.append(ctx.backend, entry("s1"))

      assert {:ok, [_entry]} = Storage.read_session(buffer, "s1")
      assert :ets.info(:"#{name}.Entries", :size) == 1
      # Filled entries are already stored, so nothing joins the queue.
      assert pending(name) == 0
    end

    test "a session in neither is unknown", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)

      assert Storage.read_session(buffer, "nope") == {:error, {:unknown_session, "nope"}}
    end

    test "list_sessions/1 unions the two, without repeats", ctx do
      buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])
      :ok = Storage.append(ctx.backend, entry("stored"))
      :ok = Storage.append(buffer, [entry("buffered"), entry("stored")])

      assert {:ok, sessions} = Storage.list_sessions(buffer)
      assert Enum.sort(sessions) == ["buffered", "stored"]
    end
  end

  describe "delete_session/2" do
    test "removes a session from the queue before it is written", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(buffer, [entry("s1"), entry("s2")])

      assert Storage.delete_session(buffer, "s1") == :ok
      assert Buffer.flush(name) == :ok

      assert Storage.read_session(ctx.backend, "s1") == {:error, {:unknown_session, "s1"}}
      assert {:ok, [_entry]} = Storage.read_session(ctx.backend, "s2")
    end

    test "removes a session the backend holds and ETS does not", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)
      :ok = Storage.append(ctx.backend, entry("s1"))

      assert Storage.delete_session(buffer, "s1") == :ok
      assert Storage.read_session(ctx.backend, "s1") == {:error, {:unknown_session, "s1"}}
    end

    test "a session in neither is unknown", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)

      assert Storage.delete_session(buffer, "nope") == {:error, {:unknown_session, "nope"}}
    end

    test "a backend that refuses the delete reports its failure", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync)
      :ok = Storage.append(buffer, entry("s1"))
      :ok = Backend.refuse(ctx.store, {:storage_failure, :down})

      assert Storage.delete_session(buffer, "s1") == :ok
    end
  end

  describe "eviction" do
    test "drops a session nothing has touched for the ttl" do
      {Buffer, name} = buffer = buffer(ttl: 50)
      :ok = Storage.append(buffer, entry("s1"))

      assert await_evicted(buffer, "s1")
      assert Storage.read_session(buffer, "s1") == {:error, {:unknown_session, "s1"}}
      assert :ets.info(:"#{name}.Touched", :size) == 0
    end

    test "keeps a session an append keeps touching" do
      buffer = buffer(ttl: 200)
      :ok = Storage.append(buffer, entry("s1"))

      for seq <- 1..4 do
        Process.sleep(60)
        :ok = Storage.append(buffer, entry("s1", seq: seq))
      end

      assert {:ok, entries} = Storage.read_session(buffer, "s1")
      assert length(entries) == 5
    end

    test "keeps a session whose entries are still queued", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000], ttl: 50)

      :ok = Storage.append(buffer, entry("s1"))

      Process.sleep(150)

      assert pending(name) == 1
      assert {:ok, [_entry]} = Storage.read_session(buffer, "s1")
    end

    test "an evicted session reads back from the backend", ctx do
      buffer = buffer(storage: ctx.backend, flush: :sync, ttl: 50)
      entry = entry("s1")
      :ok = Storage.append(buffer, entry)

      # ETS is where the eviction lands. The entry is in the backend, so a read
      # answers with it and fills ETS again.
      assert await_evicted(buffer, "s1")
      assert Storage.read_session(buffer, "s1") == {:ok, [entry]}
    end

    test "keeps a session with a live process" do
      {Buffer, name} = buffer = buffer(ttl: 50)
      session_id = "live-#{System.unique_integer([:positive])}"
      :ok = Storage.append(buffer, entry(session_id))
      task = register(session_id)

      Process.sleep(150)

      assert {:ok, [_entry]} = Storage.read_session(buffer, session_id)

      Task.shutdown(task, :brutal_kill)

      assert await_evicted(buffer, session_id)
      assert :ets.info(:"#{name}.Entries", :size) == 0
    end

    test "ttl: :infinity keeps everything" do
      buffer = buffer(ttl: :infinity)
      :ok = Storage.append(buffer, entry("s1"))

      Process.sleep(60)

      assert {:ok, [_entry]} = Storage.read_session(buffer, "s1")
    end
  end

  describe "the writer's lifetime" do
    test "a writer that dies leaves the tables and the queue where they were", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      entries = for seq <- 0..2, do: entry("s1", seq: seq)
      :ok = Storage.append(buffer, entries)
      writer = Process.whereis(name)
      monitor = Process.monitor(writer)

      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, @deadline

      # The queue is in ETS, so the writer that replaces this one picks up a batch it
      # was never told about.
      assert await_restart(name, writer)
      assert Buffer.flush(name) == :ok
      assert {:ok, stored} = Storage.read_session(ctx.backend, "s1")
      assert stored == entries
    end

    test "a stopping buffer writes what it holds", ctx do
      name = :"buffer-stopping-#{System.unique_integer([:positive])}"

      {:ok, supervisor} =
        Buffer.start_link(
          name: name,
          storage: ctx.backend,
          flush: [every: 1_000, or_after: 60_000]
        )

      entry = entry("s1")
      :ok = Storage.append({Buffer, name}, entry)

      :ok = Supervisor.stop(supervisor)

      assert Storage.read_session(ctx.backend, "s1") == {:ok, [entry]}
    end

    test "a stopped buffer takes its configuration with it", ctx do
      name = :"buffer-gone-#{System.unique_integer([:positive])}"
      {:ok, supervisor} = Buffer.start_link(name: name, storage: ctx.backend, flush: :sync)

      :ok = Supervisor.stop(supervisor)

      assert :persistent_term.get({Buffer, name}, :gone) == :gone
      assert_raise ArgumentError, fn -> Storage.read_session({Buffer, name}, "s1") end
    end
  end

  describe "telemetry" do
    setup do
      %{
        ref:
          :telemetry_test.attach_event_handlers(self(), [
            [:pea, :storage, :flush, :stop],
            [:pea, :storage, :sweep, :stop]
          ])
      }
    end

    test "a flush reports what it wrote and what is left", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(buffer, [entry("s1"), entry("s1", seq: 1)])

      assert Buffer.flush(name) == :ok

      ref = ctx.ref

      assert_receive {[:pea, :storage, :flush, :stop], ^ref, measurements,
                      %{name: ^name} = metadata}

      assert metadata == %{name: name, result: :ok}
      assert measurements.written == 2
      assert measurements.pending == 0
      assert measurements.duration >= 0
    end

    test "a refused flush reports the failure and the queue it kept", ctx do
      {Buffer, name} =
        buffer = buffer(storage: ctx.backend, flush: [every: 1_000, or_after: 60_000])

      :ok = Storage.append(buffer, entry("s1"))
      :ok = Backend.refuse(ctx.store, {:storage_failure, :down})

      assert Buffer.flush(name) == {:error, {:storage_failure, :down}}

      ref = ctx.ref

      assert_receive {[:pea, :storage, :flush, :stop], ^ref, measurements,
                      %{name: ^name} = metadata}

      assert metadata == %{name: name, result: {:error, {:storage_failure, :down}}}
      assert measurements.written == 0
      assert measurements.pending == 1
    end

    test "a sweep reports how many sessions it dropped", ctx do
      {Buffer, name} = buffer = buffer(ttl: 50)
      :ok = Storage.append(buffer, [entry("s1"), entry("s2")])

      ref = ctx.ref

      assert_receive {[:pea, :storage, :sweep, :stop], ^ref, %{evicted: 2}, %{name: ^name}},
                     @deadline
    end
  end

  defp pending({Buffer, name}), do: pending(name)
  defp pending(name), do: :ets.info(:"#{name}.Pending", :size)

  # A process registered under a session id, standing in for a live session.
  defp register(session_id) do
    parent = self()

    task =
      Task.async(fn ->
        {:ok, _pid} = Registry.register(Pea.Runtime.Registry, session_id, nil)
        send(parent, :registered)
        Process.sleep(:infinity)
      end)

    receive do
      :registered -> task
    after
      @deadline -> flunk("nothing registered under #{session_id}")
    end
  end

  defp await_pending(name, size), do: until(fn -> pending(name) == size end)

  # Polled against the table, never through `Pea.Storage.read_session/2`: a read
  # touches the session it read, so polling with one would keep the sweeper off it
  # for as long as the poll ran.
  defp await_evicted({Buffer, name}, session_id) do
    until(fn ->
      :ets.select_count(:"#{name}.Entries", [{{{session_id, :_}, :_}, [], [true]}]) == 0
    end)
  end

  defp await_restart(name, dead) do
    until(fn ->
      case Process.whereis(name) do
        nil -> false
        ^dead -> false
        pid -> is_pid(pid)
      end
    end)
  end

  # The sweeper runs on its own timer, so every eviction assertion is a poll. One
  # helper, since a deadline is the only thing any of them wait on.
  defp until(fun, waited \\ 0)

  defp until(_fun, waited) when waited >= @deadline, do: false

  defp until(fun, waited) do
    if fun.() do
      true
    else
      Process.sleep(10)
      until(fun, waited + 10)
    end
  end
end
