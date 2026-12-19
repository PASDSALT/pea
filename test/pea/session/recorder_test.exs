defmodule Pea.Session.RecorderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Pea.Content
  alias Pea.Message
  alias Pea.Session
  alias Pea.Session.Codec
  alias Pea.Session.Entry
  alias Pea.Session.Recorder

  doctest Pea.Session.Recorder

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(tmp_dir, "session.jsonl")}
  end

  describe "append/2" do
    test "creates the file if it is not there", %{path: path} do
      refute File.exists?(path)

      assert Recorder.append(path, user("hi")) == :ok
      assert File.exists?(path)
    end

    test "takes a single entry or a list", %{path: path} do
      assert Recorder.append(path, user("one")) == :ok
      assert Recorder.append(path, [user("two"), user("three")]) == :ok

      assert {:ok, entries} = Recorder.read(path)
      assert Enum.map(entries, &Message.text(&1.message)) == ["one", "two", "three"]
    end

    test "appends rather than replacing, across calls", %{path: path} do
      for text <- ["one", "two", "three"], do: Recorder.append(path, user(text))

      assert path |> File.read!() |> String.split("\n", trim: true) |> length() == 3
    end

    # JSONL is the whole point of the format: `wc -l` is the length of a session
    # and `jq` reads one turn out of it, both of which need one entry per line.
    test "writes exactly one line per entry, newline-terminated", %{path: path} do
      Recorder.append(path, [tool_result("multi\nline\noutput"), user("hi")])

      contents = File.read!(path)

      assert String.ends_with?(contents, "\n")
      assert contents |> String.split("\n", trim: true) |> length() == 2
    end

    test "every line is a JSON object carrying the entry's type", %{path: path} do
      Recorder.append(path, one_of_each_kind())

      types =
        path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&(JSON.decode!(&1) |> Map.fetch!("type")))

      assert types == ~w(user_message assistant_message tool_result compaction error)
    end

    # A missing directory is a mistyped path. Creating it would leave a tree of
    # empty logs somewhere nobody is looking for them.
    test "a missing directory is an error rather than being created", %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "no_such_dir", "session.jsonl"])

      assert Recorder.append(path, user("hi")) == {:error, :enoent}
      refute File.exists?(Path.dirname(path))
    end

    # An interrupted turn produces its message, results, and marker together, and a
    # partial group in the log would read as a turn that ended differently than it
    # did. One write call is what makes that impossible.
    test "a list is written in one call, so a group cannot be split", %{path: path} do
      entries = Enum.map(1..50, &user("turn #{&1}"))

      Recorder.append(path, entries)

      assert Recorder.read(path) == {:ok, entries}
    end
  end

  describe "read/1" do
    test "reads entries back equal to what was appended", %{path: path} do
      entries = one_of_each_kind()

      Recorder.append(path, entries)

      assert Recorder.read(path) == {:ok, entries}
    end

    test "preserves the order the lines were written in", %{path: path} do
      entries = Enum.map(1..20, &user("turn #{&1}"))

      for entry <- entries, do: Recorder.append(path, entry)

      assert Recorder.read(path) == {:ok, entries}
    end

    test "an empty file is an empty log", %{path: path} do
      File.write!(path, "")

      assert Recorder.read(path) == {:ok, []}
    end

    # A session whose log is missing and a session that has recorded nothing are
    # different situations, and only one of them is fine.
    test "a missing file is :enoent rather than an empty log", %{path: path} do
      assert Recorder.read(path) == {:error, :enoent}
    end

    test "blank and whitespace-only lines are skipped", %{path: path} do
      Recorder.append(path, user("one"))
      File.write!(path, "\n   \n\t\n", [:append])
      Recorder.append(path, user("two"))

      assert {:ok, entries} = Recorder.read(path)
      assert Enum.map(entries, &Message.text(&1.message)) == ["one", "two"]
    end

    test "a file of only blank lines reads as an empty log", %{path: path} do
      File.write!(path, "\n\n   \n")

      assert Recorder.read(path) == {:ok, []}
    end
  end

  describe "read/1 on a damaged log" do
    # Both facts are needed and they answer different questions: whether the log
    # is intact, and what it holds anyway.
    test "reports the bad lines and the entries that did parse", %{path: path} do
      good = user("one")
      also_good = user("two")

      Recorder.append(path, good)
      File.write!(path, "{not json\n", [:append])
      Recorder.append(path, also_good)

      assert {:error, {[{2, {:invalid_json, _reason}}], entries}} = Recorder.read(path)
      assert entries == [good, also_good]
    end

    test "line numbers are 1-based and count blank lines, so they match an editor",
         %{path: path} do
      File.write!(path, "\n\n{not json\n")

      assert {:error, {[{3, _reason}], []}} = Recorder.read(path)
    end

    test "reports every bad line, not just the first", %{path: path} do
      File.write!(path, "{bad\n{also bad\n")

      assert {:error, {problems, []}} = Recorder.read(path)
      assert Enum.map(problems, &elem(&1, 0)) == [1, 2]
    end

    # A crash mid-write leaves the last line short. That is the case worth
    # reporting rather than raising on or silently dropping, because the entries
    # before it are a valid history.
    test "a torn final line is a problem, and the rest still reads", %{path: path} do
      Recorder.append(path, [user("one"), user("two")])
      File.write!(path, ~s({"type":"user_mess), [:append])

      assert {:error, {[{3, {:invalid_json, _reason}}], entries}} = Recorder.read(path)
      assert Enum.map(entries, &Message.text(&1.message)) == ["one", "two"]
    end

    # A torn line can end mid-character, so the byte after the split is not valid
    # UTF-8. Nothing in the read path may assume the line is a valid string.
    test "a line torn mid-character does not crash the read", %{path: path} do
      Recorder.append(path, user("one"))
      # 0xF0 0x9F opens a four-byte character; the rest never arrived.
      File.write!(path, <<"{\"type\":\"user_message\",\"x\":\"", 0xF0, 0x9F>>, [:append])

      assert {:error, {[{2, {:invalid_json, _reason}}], entries}} = Recorder.read(path)
      assert Enum.map(entries, &Message.text(&1.message)) == ["one"]
    end

    test "a valid JSON line that is not an object is reported as such", %{path: path} do
      File.write!(path, "42\n[1, 2]\n")

      assert {:error, {problems, []}} = Recorder.read(path)

      assert problems == [
               {1, {:invalid_json, {:not_an_object, 42}}},
               {2, {:invalid_json, {:not_an_object, [1, 2]}}}
             ]
    end

    # The codec's own error, passed through rather than flattened: it names the
    # field, which is the useful thing about a line that parsed as JSON and still
    # is not an entry.
    test "a well-formed object that is not an entry carries the codec's error", %{path: path} do
      File.write!(path, ~s({"type":"nonsense"}\n))

      assert {:error, {[{1, %Codec.DecodeError{} = error}], []}} = Recorder.read(path)
      assert {error.field, error.value} == {"type", "nonsense"}
    end
  end

  describe "the round trip through a whole session" do
    # The composition 2.5 and 3.3 both need: a recorded log becomes a context
    # without anything in between knowing about files.
    test "a recorded log folds and renders", %{path: path} do
      user = user("what is in mix.exs?")
      assistant = child_assistant(user, [Content.tool_call("c1", "read", %{"path" => "mix.exs"})])
      result = child_tool_result(assistant, "c1", "defmodule Pea.MixProject do")
      final = child_assistant(result, [Content.text("your project is called pea")])

      Recorder.append(path, [user, assistant, result, final])

      assert {:ok, entries} = Recorder.read(path)
      assert {:ok, ordered} = Session.Log.order(entries)

      messages =
        ordered
        |> Session.context()
        |> Session.to_api_context(:continuation)
        |> Map.fetch!(:messages)

      assert Enum.map(messages, & &1.__struct__) == [
               Message.User,
               Message.Assistant,
               Message.ToolResult,
               Message.Assistant
             ]
    end

    # The signature is what makes a replayed log a valid request on Anthropic
    # models, and it crosses two boundaries here: the codec's, and the file's.
    test "a thinking signature survives the file", %{path: path} do
      entry =
        Entry.assistant_message(
          session_id: "s1",
          message:
            Message.assistant(
              [Content.thinking("weighing it", signature: "sig-abc"), Content.text("yes")],
              stop_reason: :stop
            )
        )

      Recorder.append(path, entry)

      assert {:ok, [read]} = Recorder.read(path)
      assert [thinking, _text] = read.message.content
      assert thinking.signature == "sig-abc"
    end

    test "non-UTF-8 tool output is stored as replaced text", %{path: path} do
      # <<255>> is never valid UTF-8 — unlike <<200, 137>>, which is a valid
      # two-byte character rather than two stray bytes.
      entry = tool_result(String.duplicate(<<255>>, 32))

      Recorder.append(path, entry)

      assert {:ok, [read]} = Recorder.read(path)
      assert [%Pea.Content.Text{text: text}] = read.content
      assert String.valid?(text)
      assert read.content == entry.content
    end
  end

  # The plan's 2.3 round-trip check, at the file level rather than the codec's.
  # Errors carry no `detail`/`partial` for the reason Pea.Session.Codec gives:
  # that pair is deliberately lossy, and codec_test.exs covers the loss itself.
  property "read(append(log)) == log" do
    check all(entries <- list_of(entry_generator(), max_length: 8)) do
      path = Path.join(System.tmp_dir!(), "pea_prop_#{Pea.Session.new_id()}.jsonl")

      try do
        assert Recorder.append(path, entries) == :ok
        assert Recorder.read(path) == {:ok, entries}
      after
        File.rm(path)
      end
    end
  end

  property "a recorded log orders the same as the entries in memory" do
    check all(log <- linear_log()) do
      path = Path.join(System.tmp_dir!(), "pea_prop_#{Pea.Session.new_id()}.jsonl")

      try do
        # Shuffled, because append order is not log order and the walk must not
        # depend on it.
        assert Recorder.append(path, Enum.shuffle(log)) == :ok
        assert {:ok, entries} = Recorder.read(path)

        assert Session.Log.order(entries) == {:ok, log}
      after
        File.rm(path)
      end
    end
  end

  defp entry_generator do
    one_of([
      gen(all(text <- string(:printable), do: user(text))),
      gen(all(content <- string(:printable), do: tool_result(content))),
      gen all(type <- member_of(Codec.error_types())) do
        Entry.error(session_id: "s1", error: Pea.Error.new(type))
      end
    ])
  end

  # A log of user messages, seqs `0` up.
  defp linear_log do
    gen all(count <- integer(0..8)) do
      Enum.reduce(1..count//1, [user("root")], fn index, [last | _rest] = acc ->
        [child(last, "e#{index}") | acc]
      end)
      |> Enum.reverse()
    end
  end

  defp user(text) do
    Entry.user_message(session_id: "s1", message: Message.user(text, timestamp: nil))
  end

  defp child(parent, text) do
    Entry.user_message(
      session_id: "s1",
      seq: parent.seq + 1,
      message: Message.user(text, timestamp: nil)
    )
  end

  defp child_assistant(parent, content) do
    Entry.assistant_message(
      session_id: "s1",
      seq: parent.seq + 1,
      message: Message.assistant(content, stop_reason: :stop, timestamp: nil)
    )
  end

  defp child_tool_result(parent, call_id, content) do
    Entry.tool_result(
      session_id: "s1",
      seq: parent.seq + 1,
      tool_call_id: call_id,
      name: "read",
      content: content
    )
  end

  defp tool_result(content) do
    Entry.tool_result(session_id: "s1", tool_call_id: "c1", name: "read", content: content)
  end

  defp one_of_each_kind do
    [
      user("hi"),
      Entry.assistant_message(
        session_id: "s1",
        message: Message.assistant([Content.text("hello")], stop_reason: :stop, timestamp: nil)
      ),
      tool_result("out"),
      Entry.compaction(session_id: "s1", summary: "summarised", strategy: "summary"),
      Entry.error(session_id: "s1", error: Pea.Error.new(:transport))
    ]
  end
end
