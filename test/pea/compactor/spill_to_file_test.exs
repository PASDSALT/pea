defmodule Pea.Compactor.SpillToFileTest do
  @moduledoc """
  A compactor with no provider, so these tests have no server.

  That absence is most of what is asserted: every `compact/3` here runs with a model
  carrying no credentials and no `:base_url`, and nothing listening, and a strategy that reached for a
  model would fail rather than pass. What is left is the file — that it is on disk,
  that `Pea.Session.Recorder.read/1` reads it back entry for entry, and that its name
  is a function of what went into it — and the note that replaced the entries.

  `@tag :tmp_dir` throughout, with the directory handed in through `:dir`. So nothing
  here writes to the real `/tmp/pea`, and a failing test leaves its spill behind for
  reading.
  """

  use ExUnit.Case, async: true

  alias Pea.Compactor.SpillToFile
  alias Pea.Compactor.Budget
  alias Pea.Message
  alias Pea.Session
  alias Pea.Session.{Entry, Recorder}
  alias Pea.Test.Env, as: TestEnv

  import Pea.Test.EntryFixtures

  doctest Pea.Compactor.SpillToFile

  # The session model the callback is handed. Its options are empty: no credentials
  # and no `:base_url`, so a strategy that called it would fail here.
  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")

  # The window the strategy is configured with, as the session would hand it over.
  @opts [context_window: 200_000]

  # The count either side of this module's mark, which is the window less the
  # default reserve of a fifth.
  @under 160_000
  @over 160_001

  test "is a compactor" do
    assert Pea.Compactor in (SpillToFile.module_info(:attributes)[:behaviour] || [])
  end

  describe "should_compact?/3" do
    test "the window and the fixture stand where the constants say" do
      assert Budget.remaining(Budget.for_turn(empty(), @opts)) == 160_000
      assert Budget.for_turn(standing_at(@over), @opts).tokens == @over
    end

    test "is false while the history is under the mark" do
      refute SpillToFile.should_compact?(standing_at(@under), @model, @opts)
    end

    test "is true once the history is over it" do
      assert SpillToFile.should_compact?(standing_at(@over), @model, @opts)
    end

    test "is true past a small window too" do
      assert SpillToFile.should_compact?(standing_at(100_000), @model, context_window: 4_096)
    end

    test "is false with no window at all" do
      refute SpillToFile.should_compact?(standing_at(100_000), @model, [])
    end
  end

  describe "compact/3" do
    @describetag :tmp_dir

    test "writes every entry to a file and names it in the note", %{tmp_dir: dir} do
      entries = exchanges(4)

      assert {:ok, note, nil} = SpillToFile.compact(entries, @model, opts(dir))

      assert note =~ SpillToFile.path(entries, opts(dir))
      assert File.exists?(SpillToFile.path(entries, opts(dir)))
    end

    test "the file is a session log the recorder reads back", %{tmp_dir: dir} do
      entries = exchanges(4)

      assert {:ok, _note, nil} = SpillToFile.compact(entries, @model, opts(dir))
      assert {:ok, read} = Recorder.read(SpillToFile.path(entries, opts(dir)))

      assert read == entries
    end

    test "one line per entry", %{tmp_dir: dir} do
      entries = exchanges(4)
      path = SpillToFile.path(entries, opts(dir))

      assert {:ok, _note, nil} = SpillToFile.compact(entries, @model, opts(dir))

      lines = path |> File.read!() |> String.split("\n", trim: true)

      assert length(lines) == 8
      assert JSON.decode!(hd(lines))["seq"] == 0
    end

    # The entries are written whole, including the call and its result, because the
    # file is the log rather than a rendering of it.
    test "writes the entries as they stand, tool entries and all", %{tmp_dir: dir} do
      entries = with_seqs(tool_exchange() ++ exchanges(2, from: 2))

      assert {:ok, _note, nil} = SpillToFile.compact(entries, @model, opts(dir))

      assert {:ok, read} = Recorder.read(SpillToFile.path(entries, opts(dir)))
      assert Enum.map(read, & &1.type) == Enum.map(entries, & &1.type)
    end

    # The entries are gone from the conversation, and the note is what the model sees
    # in their place: a pointer, and enough of a sentence to know it is one.
    test "the note replaces the history", %{tmp_dir: dir} do
      entries = exchanges(4)

      assert {:ok, note, nil} = SpillToFile.compact(entries, @model, opts(dir))

      entry =
        Entry.compaction(
          session_id: session_id(),
          seq: List.last(entries).seq + 1,
          strategy: SpillToFile.name(),
          summary: note,
          usage: nil
        )

      texts =
        Session.context(entries ++ [entry], session_id: session_id())
        |> Session.to_api_context(:continuation)
        |> Map.fetch!(:messages)
        |> Enum.map(&Message.text/1)

      assert texts == [note]
      assert note =~ "8 earlier entries"
      assert note =~ ".jsonl"
    end

    # The same entries name the same file, so a compaction retried after a failure
    # overwrites its own spill rather than leaving a second copy beside it.
    test "spilling the same entries twice leaves one file of one length", %{tmp_dir: dir} do
      entries = exchanges(4)

      assert {:ok, note, nil} = SpillToFile.compact(entries, @model, opts(dir))
      assert {:ok, ^note, nil} = SpillToFile.compact(entries, @model, opts(dir))

      assert File.ls!(dir) |> length() == 1

      assert File.read!(SpillToFile.path(entries, opts(dir)))
             |> String.split("\n", trim: true)
             |> length() == 8
    end

    test "two different spills in one session do not collide", %{tmp_dir: dir} do
      assert {:ok, _note, nil} = SpillToFile.compact(exchanges(4), @model, opts(dir))
      assert {:ok, _note, nil} = SpillToFile.compact(exchanges(6), @model, opts(dir))

      assert File.ls!(dir) |> length() == 2
    end

    # A later spill carries the earlier note, so the chain of files can be followed.
    test "spills an earlier note along with what came after it", %{tmp_dir: dir} do
      earlier =
        Entry.compaction(session_id: session_id(), summary: "earlier", strategy: "spill_to_file")

      entries = with_seqs([earlier | exchanges(1)])

      assert {:ok, _note, nil} = SpillToFile.compact(entries, @model, opts(dir))
      assert {:ok, ^entries} = Recorder.read(SpillToFile.path(entries, opts(dir)))
    end

    test "returns :noop for an empty history or one that is only an earlier note", %{
      tmp_dir: dir
    } do
      earlier =
        Entry.compaction(session_id: session_id(), summary: "earlier", strategy: "spill_to_file")

      assert SpillToFile.compact([], @model, opts(dir)) == :noop
      assert SpillToFile.compact([earlier], @model, opts(dir)) == :noop
      assert File.ls!(dir) == []
    end

    test "writes the file in `:env`", %{tmp_dir: dir} do
      env = TestEnv.new(dir, test: self())
      opts = [dir: "spills", env: env]
      entries = exchanges(3)

      assert {:ok, note, nil} = SpillToFile.compact(entries, @model, opts)

      relative = SpillToFile.path(entries, opts)
      path = Path.join(dir, relative)
      assert_received {:env_write, ^path}
      assert note =~ relative
      assert {:ok, ^entries} = Recorder.read(path)
    end

    test "makes the directory when it is not there yet", %{tmp_dir: dir} do
      nested = Path.join([dir, "spills", "today"])

      assert {:ok, _note, nil} = SpillToFile.compact(exchanges(3), @model, opts(nested))
      assert File.ls!(nested) |> length() == 1
    end

    # `Pea.Core` records the error and halts the turn. The history is unchanged.
    test "says why it could not write", %{tmp_dir: dir} do
      blocked = Path.join(dir, "occupied")
      File.write!(blocked, "not a directory\n")

      entries = exchanges(3)

      assert {:error, %Pea.Error{type: :compactor, message: message, detail: detail}} =
               SpillToFile.compact(entries, @model, opts(Path.join(blocked, "spills")))

      assert %{path: path, posix: :enotdir} = detail
      assert path =~ "occupied"
      assert message =~ path
      refute File.dir?(blocked)
    end
  end

  describe "path/2" do
    test "is under `:dir`" do
      assert SpillToFile.path(exchanges(1), dir: "/spills") |> Path.dirname() == "/spills"
    end

    test "defaults to /tmp/pea" do
      assert SpillToFile.path(exchanges(1), []) |> Path.dirname() == "/tmp/pea"
    end

    test "names the session and the entries it holds" do
      one = SpillToFile.path(exchanges(1), [])
      two = SpillToFile.path(exchanges(2), [])

      assert Path.basename(one) |> String.starts_with?(session_id() <> "-")
      assert Path.extname(one) == ".jsonl"
      assert one != two
      assert one == SpillToFile.path(exchanges(1), [])
    end
  end

  # The strategy's own options, which is where it reads the directory from.
  defp opts(dir), do: [dir: dir]
end
