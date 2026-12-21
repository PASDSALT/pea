defmodule Pea.CompactorTest do
  @moduledoc """
  The contract, checked against the smallest things that satisfy it.

  The behaviour rather than the strategy: `Pea.Compactor.Summary` has its own
  suite, and what there is to test here is that the two callbacks compose into a
  compaction. The doubles below are
  written as a strategy would be, and are anything but Summary — a contract test
  whose only subject is the one implementation stops being a contract test. The round
  trip is the shape a trigger will interpret: ask, compact, append.
  """

  use ExUnit.Case, async: true

  alias Pea.Compactor
  alias Pea.Error
  alias Pea.Message
  alias Pea.Session
  alias Pea.Session.Entry
  alias Pea.Usage

  import Pea.Test.EntryFixtures

  doctest Pea.Compactor

  # The session model every callback is handed. The doubles below read nothing off
  # it, which is what lets the contract be exercised with no provider at all.
  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")

  # Two windows for the same measured history of 5_000 tokens: one it is over, one
  # with plenty of room.
  @tight [context_window: 1_000]
  @roomy [context_window: 200_000]
  @measured 5_000

  defmodule Count do
    @moduledoc """
    Every entry, replaced by a count of what went.

    The smallest module that makes both decisions. It writes its message without a
    model, which is the point: a strategy that reaches nothing is what lets the
    contract be exercised here with no provider at all.
    """

    @behaviour Pea.Compactor

    alias Pea.Compactor.Budget
    alias Pea.Usage

    @impl Pea.Compactor
    def name, do: "count"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(context, _model, opts) do
      context |> Budget.for_turn(opts) |> Budget.over?()
    end

    @impl Pea.Compactor
    def compact([], _model, _opts), do: :noop

    def compact(entries, _model, _opts) do
      {:ok, "#{length(entries)} earlier entries", Usage.new(input: 40, output: 8)}
    end
  end

  defmodule Blank do
    @moduledoc "Hands back whitespace where a summary was the answer."

    @behaviour Pea.Compactor

    @impl Pea.Compactor
    def name, do: "blank"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(_context, _model, _opts), do: true

    @impl Pea.Compactor
    def compact(_entries, _model, _opts), do: {:ok, "  \n", nil}
  end

  defmodule NoSummary do
    @moduledoc "Hands back `nil` where a summary was the answer."

    @behaviour Pea.Compactor

    @impl Pea.Compactor
    def name, do: "no_summary"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(_context, _model, _opts), do: true

    @impl Pea.Compactor
    def compact(_entries, _model, _opts), do: {:ok, nil, nil}
  end

  defmodule Broken do
    @moduledoc """
    A strategy whose work failed on a disk rather than a wire, which is what the
    `:compactor` kind is for.
    """

    @behaviour Pea.Compactor

    @impl Pea.Compactor
    def name, do: "broken"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(_context, _model, _opts), do: true

    @impl Pea.Compactor
    def compact(_entries, _model, _opts) do
      {:error,
       Pea.Error.new(:compactor, message: "could not write /nowhere", detail: %{posix: :enospc})}
    end
  end

  # The readers of a spec, mirroring `Pea.Tool`'s: the shape is the same one a
  # configured tool takes, so a caller learns it once.
  describe "name/1 and options/1" do
    test "take either shape and return the module's own name and schema" do
      assert Compactor.name(Count) == "count"
      assert Compactor.name({Count, context_window: 4096}) == "count"
      assert Compactor.options(Count) == []
      assert Compactor.options({Count, context_window: 4096}) == []
    end
  end

  describe "module/1 and opts/1" do
    test "a bare module is itself, with no options" do
      assert Compactor.module(Count) == Count
      assert Compactor.opts(Count) == []
    end

    test "a pair splits into its module and its options" do
      spec = {Count, context_window: 4096, model: :cheap}

      assert Compactor.module(spec) == Count
      assert Compactor.opts(spec) == [context_window: 4096, model: :cheap]
    end
  end

  # The two callbacks reached through a spec, as the core and the runtime reach them.
  # A bare module and a pair both arrive at the strategy; the pair's options are the
  # callback's third argument, which the two windows make visible.
  describe "should_compact?/3 and compact/3" do
    test "a bare module reaches its callbacks with no options" do
      entries = log(4)

      refute Compactor.should_compact?(Count, standing_at(@measured), @model)
      assert {:ok, "4 earlier entries", %Usage{}} = Compactor.compact(Count, entries, @model)
    end

    test "a pair's options are the callback's third argument" do
      context = standing_at(@measured)

      assert Compactor.should_compact?({Count, @tight}, context, @model)
      refute Compactor.should_compact?({Count, @roomy}, context, @model)
    end

    test ":noop passes through" do
      assert Compactor.compact(Count, [], @model) == :noop
    end

    # A strategy that has nothing to say returns `:noop`. A blank summary would leave
    # a context with nothing in it, so it is a bug and an error.
    test "a blank summary is a strategy failure" do
      assert {:error, %Error{type: :compactor}} = Compactor.compact(Blank, log(4), @model)
    end

    test "a summary that is not a string is a strategy failure" do
      assert {:error, %Error{type: :compactor}} = Compactor.compact(NoSummary, log(4), @model)
    end

    test "a failure of the strategy's own passes through" do
      assert {:error, %Error{type: :compactor, detail: %{posix: :enospc}}} =
               Compactor.compact(Broken, log(4), @model)
    end
  end

  describe "the behaviour" do
    # The callbacks by name and arity, written out rather than read from
    # `behaviour_info/1`, so removing one from the behaviour leaves a failing test
    # naming what went instead of a check that agrees with itself.
    @callbacks [name: 0, options: 0, should_compact?: 3, compact: 3]

    test "declares exactly the four callbacks" do
      assert Enum.sort(Compactor.behaviour_info(:callbacks)) == Enum.sort(@callbacks)
    end

    test "has no optional callbacks" do
      assert Compactor.behaviour_info(:optional_callbacks) == []
    end
  end

  describe "a strategy end to end" do
    # What the core does with the callbacks' answers, by hand: ask, compact through
    # the dispatcher, build the entry, append. Which is also the howto's recipe.
    test "asks, compacts and appends" do
      entries = log(4)
      context = Session.context(entries)

      assert Compactor.should_compact?({Count, @tight}, standing_at(@measured), @model)

      assert {:ok, message, %Usage{}} =
               Compactor.compact({Count, @tight}, context.entries, @model)

      entry =
        Entry.compaction(
          seq: 4,
          session_id: session_id(),
          strategy: Count.name(),
          summary: message
        )

      applied = Session.context(entries ++ [entry])

      assert Enum.map(applied.entries, & &1.seq) == [4]

      assert applied
             |> Session.to_api_context(:continuation)
             |> Map.fetch!(:messages)
             |> Enum.map(&Message.text/1) ==
               ["4 earlier entries"]
    end

    test "does not compact a history that fits" do
      refute Count.should_compact?(standing_at(@measured), @model, @roomy)
    end
  end
end
