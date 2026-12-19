defmodule Pea.Session.LogTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Pea.Message
  alias Pea.Session
  alias Pea.Session.Entry
  alias Pea.Session.Log

  doctest Pea.Session.Log

  describe "order/1" do
    test "returns a single entry as itself" do
      root = user("hi")

      assert Log.order([root]) == {:ok, [root]}
    end

    test "an empty log is empty" do
      assert Log.order([]) == {:ok, []}
    end

    test "the input's order does not matter" do
      [a, b, c] = log(["one", "two", "three"])

      for permutation <- [[a, b, c], [c, b, a], [b, a, c], [c, a, b]] do
        assert Log.order(permutation) == {:ok, [a, b, c]}
      end
    end

    test "a log that does not start at 0 is a gap at 0" do
      assert Log.order([user("hi", seq: 1)]) == {:error, {:gap, 0}}
    end

    test "a missing seq is a gap naming it" do
      [a, _b, c] = log(["one", "two", "three"])

      assert Log.order([c, a]) == {:error, {:gap, 1}}
    end

    test "two entries with one seq are a duplicate" do
      root = user("root")

      assert Log.order([root, child(root, "left"), child(root, "right")]) ==
               {:error, {:duplicate_seq, 1}}
    end

    test "the log is exactly what context/2 wants" do
      [a, b, c] = log(["one", "two", "three"])
      {:ok, ordered} = Log.order([c, a, b])

      assert ordered
             |> Session.context()
             |> Session.to_api_context(:continuation)
             |> Map.fetch!(:messages)
             |> Enum.map(&Message.text/1) ==
               ["one", "two", "three"]
    end
  end

  describe "order!/1" do
    test "returns the log in order" do
      [a, b] = log(["one", "two"])

      assert Log.order!([b, a]) == [a, b]
    end

    test "raises naming the seq for a gap" do
      assert_raise ArgumentError, "no entry with seq 0", fn ->
        Log.order!([user("hi", seq: 1)])
      end
    end

    test "raises naming the seq for a duplicate" do
      root = user("root")

      assert_raise ArgumentError, "more than one entry with seq 1", fn ->
        Log.order!([root, child(root, "left"), child(root, "right")])
      end
    end
  end

  describe "order properties" do
    # Shuffling is what storage hands it, so this is the property that lets no
    # store sort first.
    property "any order of a log orders back to the log" do
      check all(texts <- list_of(string(:alphanumeric), min_length: 1, max_length: 12)) do
        entries = log(texts)

        assert Log.order(Enum.shuffle(entries)) == {:ok, entries}
      end
    end

    property "a log orders only when its seqs run from 0 without gaps, and then it is valid" do
      check all(seqs <- list_of(integer(0..12), max_length: 12)) do
        entries = Enum.map(seqs, &user("e#{&1}", seq: &1))

        if Enum.sort(seqs) == Enum.to_list(0..(length(seqs) - 1)//1) do
          assert {:ok, ordered} = Log.order(entries)
          assert Log.valid?(ordered)
        else
          assert {:error, {reason, _seq}} = Log.order(entries)
          assert reason in [:gap, :duplicate_seq]
        end
      end
    end
  end

  defp user(text, opts \\ []) do
    Entry.user_message(
      session_id: Keyword.get(opts, :session_id, "s1"),
      seq: Keyword.get(opts, :seq, 0),
      message: Message.user(text)
    )
  end

  # Entries with seqs from 0, one per text.
  defp log(texts) do
    texts
    |> Enum.reduce([], fn
      text, [] -> [user(text)]
      text, [previous | _rest] = acc -> [child(previous, text) | acc]
    end)
    |> Enum.reverse()
  end

  defp child(parent, text) do
    Entry.user_message(
      session_id: "s1",
      seq: parent.seq + 1,
      message: Message.user(text)
    )
  end
end
