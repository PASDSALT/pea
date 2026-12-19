defmodule Pea.Storage.ConformanceTest do
  @moduledoc """
  Asserts the `Pea.Storage` contract against an adapter, as a `use`-able test suite.

  Every assertion goes through `Pea.Storage`. The suite covers append and read,
  duplicate rejection, `list_sessions/1`, `delete_session/2`, concurrent access
  from 32 tasks, and a stored session folding and rendering. An adapter returns a
  session's entries in seq order. Session ids in the
  suite are plain ASCII. See
  [How to write a storage adapter](how-to-write-a-storage-adapter.md).

      defmodule MyAdapterTest do
        use ExUnit.Case, async: true

        use Pea.Storage.ConformanceTest,
          storage: fn -> {MyAdapter, MyAdapter.new()} end
      end

  ## Options

    * `:storage` - required. A zero-arity function returning a fresh, empty
      `t:Pea.Storage.t/0`. It runs in a `setup` block, once per test. Register
      teardown inside it with `ExUnit.Callbacks.on_exit/1`.
  """

  alias Pea.Session.Codec
  alias Pea.Session.Entry

  @doc false
  defmacro __using__(opts) do
    # A missing :storage raises at compile time, naming what to pass. The
    # alternative — a nil default reaching `setup` — fails inside every test with
    # an UndefinedFunctionError on nil, which describes the symptom instead of the
    # mistake.
    storage_fun =
      case Keyword.fetch(opts, :storage) do
        {:ok, fun} ->
          fun

        :error ->
          raise ArgumentError,
                "use Pea.Storage.ConformanceTest expects :storage, a zero-arity function " <>
                  "returning a fresh Pea.Storage.t() — e.g. " <>
                  "storage: fn -> {MyAdapter, MyAdapter.new()} end"
      end

    # Entries are built by imported helpers rather than inline in the quoted body,
    # so the generated code is assertions and nothing else. It also keeps the
    # macro from injecting aliases into a consumer's test module, where they could
    # shadow the consumer's own.
    quote do
      import Pea.Storage.ConformanceTest,
        only: [
          entry: 1,
          entry: 2,
          tool_result: 1,
          thinking_reply: 2,
          entry_kinds: 0,
          one_of_each: 1,
          groups: 2
        ]

      setup do
        {:ok, storage: unquote(storage_fun).()}
      end

      describe "conformance: append/2 and read_session/2" do
        test "an empty list is :ok and stores nothing", %{storage: storage} do
          assert Pea.Storage.append(storage, []) == :ok
          assert Pea.Storage.list_sessions(storage) == {:ok, []}
        end

        test "an entry appended is an entry read back", %{storage: storage} do
          entry = entry("s1")

          assert Pea.Storage.append(storage, entry) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [entry]}
        end

        test "entries survive the round trip unchanged", %{storage: storage} do
          # A tool result is the entry with the most to lose: multi-line,
          # multi-byte text with a quote in it, and a boolean an adapter could
          # plausibly coerce.
          entry = tool_result("s1")

          assert Pea.Storage.append(storage, entry) == :ok
          assert {:ok, [read]} = Pea.Storage.read_session(storage, "s1")
          assert read == entry
        end

        # One case per entry kind, and not a formality. Three of the kinds used to
        # be the whole of this suite's coverage, so no adapter had ever stored a
        # compaction, an error or an interruption through
        # `Pea.Storage`. "The entry that went in comes back equal" is also a
        # property of the *column* an adapter chose: a store keeping entries as
        # JSON in a jsonb column reorders object keys and normalises numbers, which
        # each kind gives a different opportunity to get wrong. Asserted per kind
        # because a single mixed group would stop at the first failure and say
        # nothing about the other six.
        for kind <- entry_kinds() do
          # Through a module attribute rather than the loop variable, because
          # `test/3`'s body compiles to its own function and cannot close over the
          # comprehension. Named for this module so it cannot collide with an
          # attribute the adapter's own test file is using.
          @conformance_kind kind

          test "a #{kind} entry survives the round trip unchanged", %{storage: storage} do
            entry = Enum.find(one_of_each("s1"), &(&1.type == @conformance_kind))

            assert entry, "no `one_of_each/1` fixture for #{@conformance_kind}"
            assert Pea.Storage.append(storage, entry) == :ok
            assert Pea.Storage.read_session(storage, "s1") == {:ok, [entry]}
          end
        end

        test "every entry kind stores in one group", %{storage: storage} do
          entries = one_of_each("s1")

          assert Pea.Storage.append(storage, entries) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, entries}
        end

        test "takes a single entry or a list", %{storage: storage} do
          one = entry("s1")
          two = entry("s1", seq: 1)

          assert Pea.Storage.append(storage, one) == :ok
          assert Pea.Storage.append(storage, [two]) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [one, two]}
        end

        test "appends accumulate across calls", %{storage: storage} do
          entries = for seq <- 0..4, do: entry("s1", seq: seq)
          for e <- entries, do: assert(Pea.Storage.append(storage, e) == :ok)

          assert Pea.Storage.read_session(storage, "s1") == {:ok, entries}
        end

        test "read_session returns seq order", %{storage: storage} do
          [first, second, third] = for seq <- 0..2, do: entry("s1", seq: seq)

          assert Pea.Storage.append(storage, second) == :ok
          assert Pea.Storage.append(storage, [third, first]) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [first, second, third]}
        end

        test "reading an unknown session is an error", %{storage: storage} do
          assert Pea.Storage.read_session(storage, "never-stored") ==
                   {:error, {:unknown_session, "never-stored"}}
        end

        test "one call may span sessions, filing each entry by its own id", %{storage: storage} do
          a = entry("s1")
          b = entry("s2")

          assert Pea.Storage.append(storage, [a, b]) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [a]}
          assert Pea.Storage.read_session(storage, "s2") == {:ok, [b]}
        end
      end

      describe "conformance: append/2 refuses a taken seq" do
        test "re-appending a stored entry is an error naming its seq", %{storage: storage} do
          entry = entry("s1")
          :ok = Pea.Storage.append(storage, entry)

          assert Pea.Storage.append(storage, entry) == {:error, {:seq_taken, {"s1", 0}}}
        end

        test "two entries with one seq: one wins, the other is :seq_taken", %{storage: storage} do
          first = entry("s1", text: "first")
          second = entry("s1", text: "second")

          assert Pea.Storage.append(storage, first) == :ok
          assert Pea.Storage.append(storage, second) == {:error, {:seq_taken, {"s1", 0}}}
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [first]}
        end

        test "a seq repeated within one call is an error naming it", %{storage: storage} do
          assert Pea.Storage.append(storage, [entry("s1", text: "a"), entry("s1", text: "b")]) ==
                   {:error, {:seq_taken, {"s1", 0}}}
        end

        # The atomicity Pea.Storage promises, and the assertion an adapter
        # inserting row-by-row fails: a group is all or nothing, so a rejected
        # group must not leave its good entries behind. A model turn and its
        # tool calls are appended together, and a half-stored group reads as a
        # turn that called fewer tools than it did.
        test "a rejected group stores none of its entries", %{storage: storage} do
          stored = entry("s1")
          :ok = Pea.Storage.append(storage, stored)

          group = [entry("s1", seq: 1), entry("s1", text: "again"), entry("s1", seq: 2)]

          assert Pea.Storage.append(storage, group) == {:error, {:seq_taken, {"s1", 0}}}
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [stored]}
        end

        test "a taken seq in a call spanning sessions names its session", %{storage: storage} do
          :ok = Pea.Storage.append(storage, entry("s2"))

          assert Pea.Storage.append(storage, [entry("s1"), entry("s2", text: "again")]) ==
                   {:error, {:seq_taken, {"s2", 0}}}

          assert Pea.Storage.read_session(storage, "s1") == {:error, {:unknown_session, "s1"}}
        end

        test "the same seq under a different session is not taken", %{storage: storage} do
          # Entries are filed per session, so two sessions holding seq 0 each is
          # not a collision. An adapter keyed on the seq alone fails here.
          one = entry("s1")
          two = entry("s2")

          assert Pea.Storage.append(storage, one) == :ok
          assert Pea.Storage.append(storage, two) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [one]}
          assert Pea.Storage.read_session(storage, "s2") == {:ok, [two]}
        end
      end

      describe "conformance: list_sessions/1" do
        test "an empty store has no sessions", %{storage: storage} do
          assert Pea.Storage.list_sessions(storage) == {:ok, []}
        end

        test "reports each session once, however many entries it has", %{storage: storage} do
          :ok = Pea.Storage.append(storage, [entry("s1"), entry("s1", seq: 1), entry("s2")])

          assert {:ok, sessions} = Pea.Storage.list_sessions(storage)
          assert Enum.sort(sessions) == ["s1", "s2"]
        end

        # Adjacent session ids where one is a prefix of another: an adapter that
        # skips ranges by appending a byte to the id has to get its sentinel right,
        # and getting it wrong loses whole sessions silently rather than crashing.
        #
        # Ordinary text only — see the module note on why no id here carries a NUL.
        test "reports sessions whose ids are prefixes of each other", %{storage: storage} do
          ids = ["a", "ab", "b", "aa", "aab"]
          :ok = Pea.Storage.append(storage, Enum.map(ids, &entry(&1)))

          assert {:ok, sessions} = Pea.Storage.list_sessions(storage)
          assert Enum.sort(sessions) == Enum.sort(ids)
        end
      end

      describe "conformance: delete_session/2" do
        test "removes the session's entries", %{storage: storage} do
          :ok = Pea.Storage.append(storage, [entry("s1"), entry("s1", seq: 1)])

          assert Pea.Storage.delete_session(storage, "s1") == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:error, {:unknown_session, "s1"}}
          assert Pea.Storage.list_sessions(storage) == {:ok, []}
        end

        test "leaves other sessions alone", %{storage: storage} do
          keep = entry("s2")
          :ok = Pea.Storage.append(storage, [entry("s1"), keep])

          assert Pea.Storage.delete_session(storage, "s1") == :ok
          assert Pea.Storage.read_session(storage, "s2") == {:ok, [keep]}
        end

        test "deleting an unknown session is an error", %{storage: storage} do
          assert Pea.Storage.delete_session(storage, "nope") ==
                   {:error, {:unknown_session, "nope"}}
        end

        test "deleting twice reports the second as unknown", %{storage: storage} do
          :ok = Pea.Storage.append(storage, entry("s1"))

          assert Pea.Storage.delete_session(storage, "s1") == :ok
          assert Pea.Storage.delete_session(storage, "s1") == {:error, {:unknown_session, "s1"}}
        end

        test "a session can be written again after being deleted", %{storage: storage} do
          :ok = Pea.Storage.append(storage, entry("s1"))
          :ok = Pea.Storage.delete_session(storage, "s1")

          fresh = entry("s1", text: "fresh")
          assert Pea.Storage.append(storage, fresh) == :ok
          assert Pea.Storage.read_session(storage, "s1") == {:ok, [fresh]}
        end
      end

      describe "conformance: concurrent access" do
        # Groups rather than single entries, because the interesting failure
        # is a group torn in half by another writer, and every group here is
        # for the same session so they all contend on one key range.
        test "concurrent appends of groups all land, none torn", %{storage: storage} do
          groups = groups("s1", 32)

          groups
          |> Task.async_stream(&Pea.Storage.append(storage, &1), max_concurrency: 32)
          |> Enum.each(fn {:ok, result} -> assert result == :ok end)

          assert Pea.Storage.read_session(storage, "s1") == {:ok, List.flatten(groups)}
        end

        test "concurrent appends to different sessions all land", %{storage: storage} do
          1..32
          |> Task.async_stream(
            fn i -> Pea.Storage.append(storage, entry("s#{i}")) end,
            max_concurrency: 32
          )
          |> Enum.each(fn {:ok, result} -> assert result == :ok end)

          assert {:ok, sessions} = Pea.Storage.list_sessions(storage)
          assert length(sessions) == 32
        end

        # Exactly one writer wins a race for the same seqs, and the losers say why.
        # An adapter checking-then-inserting without atomicity fails here, and
        # only under contention — which is the argument for the test existing.
        test "racing appends of identical entries produce exactly one winner", %{
          storage: storage
        } do
          group = [entry("s1"), entry("s1", seq: 1)]

          results =
            1..32
            |> Task.async_stream(fn _ -> Pea.Storage.append(storage, group) end,
              max_concurrency: 32
            )
            |> Enum.map(fn {:ok, result} -> result end)

          assert Enum.count(results, &(&1 == :ok)) == 1

          for result <- results, result != :ok do
            assert {:error, {:seq_taken, {"s1", _seq}}} = result
          end

          assert Pea.Storage.read_session(storage, "s1") == {:ok, group}
        end

        # Reads concurrent with writes must not *fail* or return malformed
        # entries. That is the only claim made here, and it is a weaker one than
        # it looks: see the module note, where a concurrent reader is **not**
        # promised a whole group. This covers whether reading during a write is
        # safe, and says nothing about isolation.
        test "reading during concurrent writes returns well-formed entries", %{storage: storage} do
          groups = groups("s1", 16)

          writers =
            Task.async_stream(groups, &Pea.Storage.append(storage, &1), max_concurrency: 16)

          reads =
            for _ <- 1..200 do
              case Pea.Storage.read_session(storage, "s1") do
                {:ok, entries} -> entries
                {:error, {:unknown_session, "s1"}} -> []
              end
            end

          Enum.each(writers, fn {:ok, result} -> assert result == :ok end)

          # Every entry ever observed is one that was written, intact, and every
          # read is in seq order.
          expected = List.flatten(groups)

          for entries <- reads do
            assert entries == Enum.sort_by(entries, & &1.seq)
            assert Enum.all?(entries, &(&1 in expected))
          end

          # And once the writes are done, everything is there.
          assert Pea.Storage.read_session(storage, "s1") == {:ok, expected}
        end
      end

      describe "conformance: the round trip a session actually makes" do
        # The round trip a resumed session makes: write a conversation, then read
        # it back, order it and fold it, with no in-memory state
        # carried over. This is the assertion that the layers compose, rather
        # than each working alone.
        test "a stored session folds and renders from storage alone", %{storage: storage} do
          user = entry("s1", text: "what is 2 + 2")
          assistant = thinking_reply(user, signature: "sig-1")

          :ok = Pea.Storage.append(storage, [user, assistant])

          assert {:ok, entries} = Pea.Storage.read_session(storage, "s1")
          # No alias: the quoted body must not inject one into the consumer's module.
          # credo:disable-for-next-line Credo.Check.Design.AliasUsage
          assert {:ok, ordered} = Pea.Session.Log.order(entries)

          messages =
            ordered
            |> Pea.Session.context()
            |> Pea.Session.to_api_context(:continuation)
            |> Map.fetch!(:messages)

          assert Enum.map(messages, &Pea.Message.text/1) == ["what is 2 + 2", "4"]

          # The signature survives storage, which is what a provider requires
          # when replaying a turn that led to a tool call.
          assert [_user, rendered] = messages
          assert [thinking, _text] = rendered.content
          assert thinking.signature == "sig-1"
        end
      end
    end
  end

  @doc """
  Builds a user-message entry under `session_id`.

  Imported into the test module by `use Pea.Storage.ConformanceTest`.

  ## Options

    * `:seq` - the entry's seq. Defaults to `0`.
    * `:text` - the message text. Defaults to `"hi"`.
  """
  @spec entry(String.t(), keyword()) :: Entry.UserMessage.t()
  def entry(session_id, opts \\ []) do
    Entry.user_message(
      session_id: session_id,
      seq: Keyword.get(opts, :seq, 0),
      message: Pea.Message.user(Keyword.get(opts, :text, "hi"), timestamp: nil)
    )
  end

  @doc false
  @spec tool_result(String.t()) :: Entry.ToolResult.t()
  def tool_result(session_id) do
    Entry.tool_result(
      session_id: session_id,
      tool_call_id: "call-1",
      name: "bash",
      content: [
        Pea.Content.text("line one\n☃ said \"two\"\n"),
        Pea.Content.image(<<137, 80>>, "image/png")
      ],
      error?: true
    )
  end

  @doc false
  @spec thinking_reply(Entry.t(), keyword()) :: Entry.AssistantMessage.t()
  def thinking_reply(parent, opts \\ []) do
    content = [
      Pea.Content.thinking("adding", signature: Keyword.get(opts, :signature, "sig-1")),
      Pea.Content.text("4")
    ]

    Entry.assistant_message(
      session_id: parent.session_id,
      seq: parent.seq + 1,
      message: Pea.Message.assistant(content, timestamp: nil)
    )
  end

  @doc false
  @spec entry_kinds() :: [Pea.Session.Entry.type()]
  def entry_kinds do
    Codec.entry_types()
    |> Map.values()
    |> Enum.map(&struct(&1).type)
    |> Enum.sort()
  end

  @doc false
  @spec one_of_each(String.t()) :: [Entry.t()]
  def one_of_each(session_id) do
    user = entry(session_id, text: "run the tests")
    assistant = thinking_reply(user)

    arguments = %{"command" => "mix test", "timeout" => 30, "quiet" => false}

    call =
      Entry.assistant_message(
        session_id: session_id,
        seq: assistant.seq + 1,
        message:
          Pea.Message.assistant([Pea.Content.tool_call("call-1", "bash", arguments)],
            stop_reason: :tool_use,
            timestamp: nil
          )
      )

    result = %{tool_result(session_id) | seq: call.seq + 1}

    compaction =
      Entry.compaction(
        session_id: session_id,
        seq: result.seq + 1,
        summary: "they ran the tests",
        strategy: "summary",
        usage: Pea.Usage.new(input: 100, output: 20)
      )

    pruned =
      Entry.compaction(
        session_id: session_id,
        seq: compaction.seq + 1,
        summary: "[earlier conversation moved to a file]",
        strategy: "spill_to_file"
      )

    error =
      Entry.error(
        session_id: session_id,
        seq: pruned.seq + 1,
        error: Pea.Error.new(:transport, message: "socket closed", status: 502),
        phase: "call_model"
      )

    interruption =
      Entry.interruption(session_id: session_id, seq: error.seq + 1)

    notification =
      Entry.notification(
        session_id: session_id,
        seq: interruption.seq + 1,
        source: "task:t1",
        content: [Pea.Content.text("exited 0"), Pea.Content.image(<<137, 80>>, "image/png")],
        timestamp: ~U[2026-09-12 10:00:00.123Z]
      )

    [user, assistant, call, result, compaction, pruned, error, interruption, notification]
  end

  @doc false
  @spec groups(String.t(), pos_integer()) :: [[Entry.t()]]
  def groups(session_id, count) do
    for group <- 0..(count - 1) do
      root = entry(session_id, seq: 3 * group, text: "writer #{group}")

      [
        root,
        entry(session_id, seq: root.seq + 1),
        entry(session_id, seq: root.seq + 2)
      ]
    end
  end
end
