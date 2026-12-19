defmodule Pea.Storage.JsonlTest.Start do
  @moduledoc """
  Starting a JSONL store under the test supervisor, on a directory of its own.

  The directory is removed on exit. `ExUnit` stops supervised children in reverse
  order, so a buffer started after a store still has it to flush to on the way out.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1, on_exit: 1]

  alias Pea.Storage.Jsonl

  @doc "A fresh, empty directory removed on exit."
  @spec dir() :: Path.t()
  def dir do
    dir = Path.join(System.tmp_dir!(), "pea-jsonl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    dir
  end

  @doc "A supervised store and the storage pair naming it."
  @spec store(keyword()) :: Pea.Storage.t()
  def store(opts \\ []) do
    name = :"jsonl-#{System.unique_integer([:positive])}"
    opts = opts |> Keyword.put_new_lazy(:dir, &dir/0) |> Keyword.put(:name, name)
    start_supervised!({Jsonl, opts})

    {Jsonl, name}
  end
end

defmodule Pea.Storage.JsonlConformanceTest do
  use ExUnit.Case, async: true

  import Pea.Storage.JsonlTest.Start

  use Pea.Storage.ConformanceTest, storage: fn -> store() end
end

defmodule Pea.Storage.JsonlSyncConformanceTest do
  use ExUnit.Case, async: true

  import Pea.Storage.JsonlTest.Start

  use Pea.Storage.ConformanceTest, storage: fn -> store(sync: true) end
end

defmodule Pea.Storage.JsonlTest do
  use ExUnit.Case, async: true

  import Pea.Storage.JsonlTest.Start
  import Pea.Storage.ConformanceTest, only: [entry: 1, entry: 2]

  alias Pea.Session.Recorder
  alias Pea.Storage
  alias Pea.Storage.Buffer
  alias Pea.Storage.Jsonl

  doctest Pea.Storage.Jsonl

  @deadline 2_000

  describe "options" do
    test "refuses a key that is not a store's" do
      assert_raise ArgumentError, ~r/\[:nope\] are not a JSONL store's options/, fn ->
        Jsonl.start_link(name: :nope_store, dir: dir(), nope: 1)
      end
    end

    test "requires :dir" do
      assert_raise KeyError, fn -> Jsonl.start_link(name: :no_dir_store) end
    end

    test "refuses a :dir that is not a directory" do
      missing = Path.join(dir(), "missing")

      assert_raise ArgumentError, ~r/existing directory/, fn ->
        Jsonl.start_link(name: :missing_dir_store, dir: missing)
      end

      refute File.exists?(missing)
    end

    test "refuses a :sync that is not a boolean" do
      assert_raise ArgumentError, ~r/:sync must be true or false/, fn ->
        Jsonl.start_link(name: :bad_sync_store, dir: dir(), sync: :always)
      end
    end

    test "the child spec is keyed on the name" do
      assert %{id: {Jsonl, MyApp.Log}} = Jsonl.child_spec(name: MyApp.Log, dir: "x")
    end
  end

  describe "files" do
    setup do
      dir = dir()
      {:ok, dir: dir, storage: store(dir: dir)}
    end

    test "a session is one file named for its id", ctx do
      :ok = Storage.append(ctx.storage, entry("s1"))

      assert File.ls!(ctx.dir) == ["s1.jsonl"]
    end

    test "the file reads with Recorder.read/1 in append order, read_session/2 in seq order",
         ctx do
      [a, b, c] = for seq <- 0..2, do: entry("s1", seq: seq)

      :ok = Storage.append(ctx.storage, c)
      :ok = Storage.append(ctx.storage, [a, b])

      assert Recorder.read(Path.join(ctx.dir, "s1.jsonl")) == {:ok, [c, a, b]}
      assert Storage.read_session(ctx.storage, "s1") == {:ok, [a, b, c]}
    end

    test "a group spanning two sessions lands in two files", ctx do
      :ok = Storage.append(ctx.storage, [entry("s1"), entry("s2")])

      assert Enum.sort(File.ls!(ctx.dir)) == ["s1.jsonl", "s2.jsonl"]
    end

    test "an id the filesystem could not take round-trips through the file name", ctx do
      unsafe = ["a/b", "..", "%41", "with space", "nul\0byte", "héllo", "dots.and.more", ""]

      for id <- unsafe, do: :ok = Storage.append(ctx.storage, entry(id))

      assert {:ok, sessions} = Storage.list_sessions(ctx.storage)
      assert Enum.sort(sessions) == Enum.sort(unsafe)

      for id <- unsafe do
        assert {:ok, [%{session_id: ^id}]} = Storage.read_session(ctx.storage, id)
      end

      for name <- File.ls!(ctx.dir) do
        assert name =~ ~r/\A[A-Za-z0-9_%-]*\.jsonl\z/
      end
    end

    test "a file this store did not write is not a session", ctx do
      File.write!(Path.join(ctx.dir, "notes.txt"), "")
      File.write!(Path.join(ctx.dir, "s1.jsonl.bak"), "")
      File.write!(Path.join(ctx.dir, "bad%zz.jsonl"), "")
      File.write!(Path.join(ctx.dir, "café.jsonl"), "")

      assert Storage.list_sessions(ctx.storage) == {:ok, []}
    end

    test "an empty file is an unknown session, and appends fill it", ctx do
      File.write!(Path.join(ctx.dir, "s1.jsonl"), "")

      assert Storage.read_session(ctx.storage, "s1") == {:error, {:unknown_session, "s1"}}

      e = entry("s1")
      :ok = Storage.append(ctx.storage, e)

      assert Storage.read_session(ctx.storage, "s1") == {:ok, [e]}
    end

    test "a line that does not decode is a storage failure, on read and on append", ctx do
      File.write!(Path.join(ctx.dir, "s1.jsonl"), "{oops\n")

      assert {:error, {:storage_failure, {:bad_lines, [{1, {:invalid_json, _}}]}}} =
               Storage.read_session(ctx.storage, "s1")

      assert {:error, {:storage_failure, {:bad_lines, _}}} =
               Storage.append(ctx.storage, entry("s1"))
    end

    test "a directory that has gone is a storage failure", ctx do
      File.rm_rf!(ctx.dir)

      assert Storage.list_sessions(ctx.storage) == {:error, {:storage_failure, :enoent}}
      assert Storage.append(ctx.storage, entry("s1")) == {:error, {:storage_failure, :enoent}}
    end

    test "sync: true writes the same files" do
      dir = dir()
      storage = store(dir: dir, sync: true)
      e = entry("s1")

      :ok = Storage.append(storage, e)

      assert Recorder.read(Path.join(dir, "s1.jsonl")) == {:ok, [e]}
      assert File.ls!(dir) == ["s1.jsonl"]
    end

    test "a rejected group writes nothing", ctx do
      e = entry("s1")
      :ok = Storage.append(ctx.storage, e)
      path = Path.join(ctx.dir, "s1.jsonl")
      before = File.read!(path)

      assert {:error, {:seq_taken, {"s1", 0}}} =
               Storage.append(ctx.storage, [entry("s1", seq: 1), e])

      assert File.read!(path) == before
    end
  end

  describe "the writer's lifetime" do
    test "a killed writer keeps the files and refuses a taken seq afterwards" do
      {Jsonl, name} = storage = store()
      e = entry("s1")
      :ok = Storage.append(storage, e)

      pid = Process.whereis(name)
      Process.exit(pid, :kill)
      restarted(name, pid)

      assert Storage.append(storage, e) == {:error, {:seq_taken, {"s1", 0}}}
      assert Storage.append(storage, entry("s1", seq: 1)) == :ok
      assert {:ok, entries} = Storage.read_session(storage, "s1")
      assert length(entries) == 2
    end
  end

  describe "batch recovery" do
    test "cached A/B failure leaves A unchanged and both sequences retryable" do
      dir = dir()
      storage = store(dir: dir)
      a = Path.join(dir, "a.jsonl")
      b = Path.join(dir, "b.jsonl")
      assert :ok = Storage.append(storage, [entry("a"), entry("b")])
      before_a = File.read!(a)
      before_b = File.read!(b)
      File.rm!(b)
      File.mkdir!(b)

      batch = [entry("a", seq: 1), entry("b", seq: 1)]
      assert {:error, {:storage_failure, _}} = Storage.append(storage, batch)
      assert File.read!(a) == before_a
      File.rmdir!(b)
      File.write!(b, before_b)
      assert :ok = Storage.append(storage, batch)
      assert {:ok, [_, %{seq: 1}]} = Storage.read_session(storage, "a")
      assert {:ok, [_, %{seq: 1}]} = Storage.read_session(storage, "b")
    end

    test "a write failure after A rolls back bytes and keeps cached sequences retryable" do
      for sync <- [false, true] do
        dir = dir()
        storage = store(dir: dir, sync: sync)
        assert :ok = Storage.append(storage, [entry("a"), entry("b")])
        a = Path.join(dir, "a.jsonl")
        b = Path.join(dir, "b.jsonl")
        before_a = File.read!(a)
        before_b = File.read!(b)
        File.chmod!(b, 0o444)
        batch = [entry("a", seq: 1), entry("b", seq: 1)]

        try do
          assert {:error, {:storage_failure, :eacces}} = Storage.append(storage, batch)
          assert File.read!(a) == before_a
          assert File.read!(b) == before_b
          refute File.exists?(Path.join(dir, ".pea-jsonl-undo"))
        after
          File.chmod!(b, 0o644)
        end

        assert :ok = Storage.append(storage, batch)
        assert {:ok, [_, %{seq: 1}]} = Storage.read_session(storage, "a")
        assert {:ok, [_, %{seq: 1}]} = Storage.read_session(storage, "b")
      end
    end

    test "rollback failure blocks every callback until restart recovery" do
      dir = dir()
      {Jsonl, name} = storage = store(dir: dir)
      assert :ok = Storage.append(storage, [entry("a"), entry("b")])
      b = Path.join(dir, "b.jsonl")
      File.chmod!(b, 0o000)

      try do
        assert {:error, {:storage_failure, {:rollback_failed, :eacces, :eacces}}} =
                 Storage.append(storage, [entry("a", seq: 1), entry("b", seq: 1)])

        assert {:error, {:storage_failure, _}} = Storage.read_session(storage, "a")
        assert {:error, {:storage_failure, _}} = Storage.list_sessions(storage)
        assert {:error, {:storage_failure, _}} = Storage.delete_session(storage, "a")
        assert {:error, {:storage_failure, _}} = Storage.append(storage, [])
        assert File.exists?(Path.join(dir, ".pea-jsonl-undo"))
      after
        File.chmod!(b, 0o644)
      end

      pid = Process.whereis(name)
      Process.exit(pid, :kill)
      restarted(name, pid)
      assert {:ok, [%{seq: 0}]} = Storage.read_session(storage, "a")
      assert :ok = Storage.append(storage, [entry("a", seq: 1), entry("b", seq: 1)])
    end

    test "restart rolls back an interrupted batch, including newly created files" do
      for sync <- [false, true] do
        dir = dir()
        {Jsonl, name} = storage = store(dir: dir, sync: sync)
        assert :ok = Storage.append(storage, entry("a"))
        a = Path.join(dir, "a.jsonl")
        original = File.read!(a)
        pid = Process.whereis(name)
        :ok = :sys.suspend(pid)
        # Reproduce the persisted state after A and a new B were written,
        # before the commit's journal unlink. Recovery must be idempotent.
        journal(dir, [["a.jsonl", byte_size(original)], ["b.jsonl", nil]])
        Recorder.append(a, entry("a", seq: 1))
        Recorder.append(Path.join(dir, "b.jsonl"), entry("b"))
        Process.exit(pid, :kill)
        restarted(name, pid)
        assert File.read!(a) == original
        refute File.exists?(Path.join(dir, "b.jsonl"))
        assert {:ok, ["a"]} = Storage.list_sessions(storage)
        assert :ok = Storage.append(storage, [entry("a", seq: 1), entry("b")])
        assert Enum.sort(File.ls!(dir)) == ["a.jsonl", "b.jsonl"]
      end
    end

    test "corrupt and impossible recovery journals fail startup closed" do
      for kind <- [:corrupt, :missing, :short, :traversal] do
        dir = dir()

        case kind do
          :corrupt ->
            File.write!(Path.join(dir, ".pea-jsonl-undo"), "broken")

          :missing ->
            journal(dir, [["a.jsonl", 10]])

          :short ->
            File.write!(Path.join(dir, "a.jsonl"), "x")
            journal(dir, [["a.jsonl", 10]])

          :traversal ->
            journal(dir, [["../outside.jsonl", nil]])
        end

        name = :"bad-journal-#{System.unique_integer([:positive])}"
        # Unlinked startup lets the test inspect init's refusal directly.
        assert {:error, {:storage_failure, _}} =
                 GenServer.start(Jsonl, %{name: name, dir: dir, sync: false})

        assert File.exists?(Path.join(dir, ".pea-jsonl-undo"))
      end
    end

    test "one directory has only one owner within the VM" do
      dir = dir()
      store(dir: dir)

      assert {:error, {:storage_failure, :directory_owned}} =
               GenServer.start(Jsonl, %{name: :second_owner, dir: dir, sync: false})
    end

    test "empty append needs no journal and imported terminal newline is repaired" do
      for sync <- [false, true] do
        dir = dir()
        storage = store(dir: dir, sync: sync)
        assert :ok = Storage.append(storage, [])
        assert File.ls!(dir) == []
        a = entry("a")
        b = entry("a", seq: 1)
        path = Path.join(dir, "a.jsonl")

        File.write!(
          path,
          a |> Recorder.lines() |> IO.iodata_to_binary() |> String.trim_trailing("\n")
        )

        assert :ok = Storage.append(storage, b)
        assert Recorder.read(path) == {:ok, [a, b]}
      end
    end
  end

  defp journal(dir, originals) do
    payload = JSON.encode!(originals)

    File.write!(
      Path.join(dir, ".pea-jsonl-undo"),
      JSON.encode!(%{
        "version" => 1,
        "payload" => payload,
        "sha256" => Base.encode16(:crypto.hash(:sha256, payload))
      })
    )
  end

  describe "behind a buffer" do
    test "a flush writes the buffered entries to disk" do
      dir = dir()
      jsonl = store(dir: dir)
      name = :"buffer-#{System.unique_integer([:positive])}"

      start_supervised!(
        {Buffer,
         name: name, storage: jsonl, flush: [every: 1_000, or_after: 60_000], ttl: :infinity}
      )

      [a, b] = group = [entry("s1"), entry("s1", seq: 1)]
      :ok = Storage.append({Buffer, name}, group)
      assert Storage.list_sessions(jsonl) == {:ok, []}

      :ok = Buffer.flush(name)

      path = Path.join(dir, "s1.jsonl")
      assert {:ok, read} = Recorder.read(path)
      assert read == [a, b]
      assert types(path) == ["user_message", "user_message"]
    end
  end

  defp types(path) do
    path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!(&1)["type"])
  end

  defp restarted(name, old, waited \\ 0) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        pid

      _not_yet when waited < @deadline ->
        Process.sleep(10)
        restarted(name, old, waited + 10)

      _not_yet ->
        flunk("#{inspect(name)} did not restart within #{@deadline}ms")
    end
  end
end
