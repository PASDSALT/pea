defmodule Pea.Compactor.BudgetTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Pea.Test.EntryFixtures

  alias Pea.Compactor.Budget
  alias Pea.Session.Entry
  alias Pea.{Content, Message, Session, Usage}

  doctest Pea.Compactor.Budget

  # Haiku's window, which every expectation below that names 200_000 is measured
  # against.
  @haiku_window 200_000

  describe "new/1" do
    test "holds the window it is given" do
      assert Budget.new(context_window: @haiku_window).window == @haiku_window
    end

    test "starts at zero tokens" do
      assert Budget.new(context_window: @haiku_window).tokens == 0
    end

    # A window is what buys the pre-flight check, so a budget without one is still a
    # budget and simply has no room to measure against.
    test "no window at all is a budget" do
      budget = Budget.new()

      assert budget.window == nil
    end

    # Refused where it is passed rather than four functions later: a string or a zero
    # fails `new/1`'s own guard at construction instead of reaching `remaining/1` and
    # failing there against a struct field.
    test "a window that is not a positive integer is refused at construction" do
      for bad <- [0, -1, "4096", 4096.0] do
        assert_raise FunctionClauseError, fn -> Budget.new(context_window: bad) end
      end
    end
  end

  # The window from the options and the count from the newest measured reply,
  # folded into one reading. The tests below pin each field to its source.
  describe "for_turn/2" do
    test "the window is the strategy's, the count the last reply's usage" do
      context = Session.context([user_entry(0), reply(1, Usage.new(input: 900, output: 100))])
      budget = Budget.for_turn(context, context_window: @haiku_window)

      assert budget.window == @haiku_window
      assert budget.tokens == 1_000
    end

    test "the newest reply with usage wins" do
      entries = [
        user_entry(0),
        reply(1, Usage.new(input: 100)),
        user_entry(2),
        reply(3, Usage.new(input: 5_000))
      ]

      assert Budget.for_turn(Session.context(entries), []).tokens == 5_000
    end

    # Bedrock's only usage frame arrives after the stop frame, so a cancelled
    # generation there reports none at all. The reading falls back to the reply
    # before it.
    test "a reply with no usage, or usage of zero, is passed over" do
      entries = [
        user_entry(0),
        reply(1, Usage.new(input: 700)),
        user_entry(2),
        reply(3, nil),
        user_entry(4),
        reply(5, Usage.new())
      ]

      assert Budget.for_turn(Session.context(entries), []).tokens == 700
    end

    test "a context with no measured reply reads zero" do
      assert Budget.for_turn(Session.context([user_entry(0, "hello there")]), []).tokens == 0
      assert Budget.for_turn(empty(), context_window: @haiku_window).tokens == 0
    end

    # The context starts at the compaction, so the reply before it is not read.
    test "usage from before the latest compaction is not read" do
      entries =
        with_seqs([
          user_entry(0),
          reply(0, Usage.new(input: 150_000)),
          compaction_entry(0),
          user_entry(0, "next")
        ])

      assert Budget.for_turn(Session.context(entries), []).tokens == 0
    end

    test "reads nothing else from the options" do
      opts = [context_window: @haiku_window, model: :cheap, env: %{}]

      assert Budget.for_turn(empty(), opts) ==
               Budget.for_turn(empty(), context_window: @haiku_window)
    end

    test "no window is a budget with no room" do
      budget = Budget.for_turn(empty(), [])

      assert budget.window == nil
      assert Budget.remaining(budget) == 0
      refute Budget.over?(budget)
    end

    # The first turn that reads the option is where a bad window fails, with the guard
    # `new/1` already carries.
    test "a window that is not a positive integer is refused" do
      for bad <- [0, "big", 4096.0] do
        assert_raise FunctionClauseError, fn ->
          Budget.for_turn(empty(), context_window: bad)
        end
      end
    end
  end

  describe "with_usage/2" do
    # Reasoning tokens are already inside output, as `Pea.Usage.total/1` says, so
    # they are not added again.
    test "usage is summed from its four components" do
      usage =
        Usage.new(
          input: 100,
          cache_read: 10,
          cache_write: 5,
          output: 20,
          reasoning: 15
        )

      assert Budget.with_usage(Budget.new(context_window: @haiku_window), usage).tokens == 135
    end

    test "a nil usage leaves the figure alone rather than zeroing it" do
      measured = Budget.with_usage(Budget.new(), Usage.new(input: 5_000))

      assert Budget.with_usage(measured, nil) == measured
    end
  end

  describe "reserve and mark/1" do
    test "the reserve defaults to a fifth of the window" do
      budget = Budget.new(context_window: @haiku_window)

      assert budget.reserve == 40_000
      assert Budget.mark(budget) == 160_000
    end

    test "an explicit reserve replaces the default" do
      budget = Budget.for_turn(empty(), context_window: @haiku_window, reserve: 16_000)

      assert Budget.mark(budget) == 184_000
    end

    test "no window has no reserve and a mark of zero" do
      assert Budget.new().reserve == 0
      assert Budget.mark(Budget.new()) == 0
    end

    # A reserve wider than the window leaves no room at all, and a context with no
    # reading is still not over it.
    test "a reserve past the window marks at zero" do
      budget = Budget.new(context_window: 4_096, reserve: 16_000)

      assert Budget.mark(budget) == 0
      refute Budget.over?(budget)
      assert Budget.over?(Budget.with_usage(budget, Usage.new(input: 1)))
    end

    test "a reserve that is not a non-negative integer is refused" do
      for bad <- [-1, "16k", 1.5] do
        assert_raise FunctionClauseError, fn ->
          Budget.new(context_window: @haiku_window, reserve: bad)
        end
      end
    end
  end

  describe "remaining/1" do
    test "room for the history is the window less the reserve" do
      assert Budget.remaining(Budget.new(context_window: @haiku_window)) == 160_000
    end

    # Nothing clamps: a history past the mark reads as the negative figure it is.
    test "goes negative once the history is over the mark" do
      budget =
        Budget.new(context_window: 4096, reserve: 0)
        |> Budget.with_usage(Usage.new(input: 200_000))

      assert Budget.remaining(budget) == -195_904
    end

    # Zero rather than nil, so a strategy comparing `remaining/1` against its own
    # threshold sees a number. A session with no stated window compacts on the
    # provider's refusal alone.
    test "no window counts as a window of zero" do
      assert Budget.remaining(Budget.new()) == 0
      assert Budget.remaining(Budget.new() |> Budget.with_usage(Usage.new(input: 500))) == -500
    end
  end

  describe "over?/1" do
    test "the comparison is against the mark" do
      budget =
        Budget.new(context_window: @haiku_window) |> Budget.with_usage(Usage.new(input: 160_001))

      assert Budget.over?(budget)
      refute Budget.over?(Budget.with_usage(budget, Usage.new(input: 160_000)))
    end

    test "the boundary is exclusive, so a history at the mark is not over" do
      budget =
        Budget.new(context_window: 100_000, reserve: 0)
        |> Budget.with_usage(Usage.new(input: 100_000))

      refute Budget.over?(budget)
      assert Budget.over?(Budget.with_usage(budget, Usage.new(input: 100_001)))
    end

    # The window is the whole limit, however small. A history far past a 4096 window
    # is over it.
    test "a small window is still the limit" do
      budget = Budget.new(context_window: 4096) |> Budget.with_usage(Usage.new(input: 99_999))

      assert Budget.over?(budget)
    end

    # The pre-flight check goes quiet without a window, which is what leaves a
    # session compacting reactively: nothing is over however large the history got.
    test "no window means nothing is over it either" do
      budget = Budget.new() |> Budget.with_usage(Usage.new(input: 999_999))

      refute Budget.over?(budget)
    end
  end

  describe "properties" do
    property "the reading is the total of the newest nonzero usage" do
      check all(usages <- list_of(one_of([constant(nil), usage()]), max_length: 8)) do
        entries =
          usages
          |> Enum.flat_map(&[user_entry(0), reply(0, &1)])
          |> with_seqs()

        expected =
          usages
          |> Enum.reverse()
          |> Enum.find_value(0, fn
            %Usage{} = usage -> if Usage.total(usage) > 0, do: Usage.total(usage)
            nil -> nil
          end)

        context = Session.context(entries, session_id: session_id())

        assert Budget.for_turn(context, []).tokens == expected
      end
    end
  end

  defp usage do
    gen all(
          input <- non_negative_integer(),
          output <- non_negative_integer(),
          cache_read <- non_negative_integer()
        ) do
      Usage.new(input: input, output: output, cache_read: cache_read)
    end
  end

  defp reply(seq, usage) do
    Entry.assistant_message(
      seq: seq,
      session_id: session_id(),
      message: Message.assistant([Content.text("ok")], stop_reason: :stop, usage: usage)
    )
  end
end
