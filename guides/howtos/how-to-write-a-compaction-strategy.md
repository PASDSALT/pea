# How to write a compaction strategy

This guide shows how to implement the `Pea.Compactor` behaviour, and how to reuse
`Pea.Compactor.Summary.text/3` for a model-written summary. To configure the
built-in strategies, see [How to configure compaction](how-to-configure-compaction.md).

## Implement the Pea.Compactor behaviour

Create a module that declares `@behaviour Pea.Compactor` and implements
`c:Pea.Compactor.name/0`, `c:Pea.Compactor.options/0`,
`c:Pea.Compactor.should_compact?/3`, and `c:Pea.Compactor.compact/3`.

`c:Pea.Compactor.compact/3` takes the active context entries and returns the text
that replaces them. The example below replaces them with a count:

```elixir
defmodule MyApp.Compactor.Count do
  @behaviour Pea.Compactor

  alias Pea.Compactor.Budget

  @impl Pea.Compactor
  def name, do: "count"

  @impl Pea.Compactor
  def options do
    [
      context_window: [
        type: :pos_integer,
        doc: "Tokens in the model's context window."
      ]
    ]
  end

  @impl Pea.Compactor
  def should_compact?(context, _model, opts) do
    context
    |> Budget.for_turn(opts)
    |> Budget.over?()
  end

  @impl Pea.Compactor
  def compact([], _model, _opts), do: :noop

  def compact(entries, _model, _opts) do
    {:ok, "[#{length(entries)} earlier entries were dropped]", nil}
  end
end
```

Pass the strategy to `Pea.start_session/1` as `{MyApp.Compactor.Count, context_window: 200_000}`.

## Summarize with Pea.Compactor.Summary

`Pea.Compactor.Summary.text/3` sends entries to a model and returns the summary
text and usage. `Pea.Compactor.Summary.summary_model/2` reduces the session model
to its connection options and sets the output cap:

```elixir
@impl Pea.Compactor
def compact([], _model, _opts), do: :noop

def compact(entries, model, _opts) do
  case Pea.Compactor.Summary.text(entries, Pea.Compactor.Summary.summary_model(model)) do
    {:ok, "", _usage} -> {:error, Pea.Error.new(:compactor, message: "blank summary")}
    {:ok, text, usage} -> {:ok, text, usage}
    {:error, %Pea.Error{}} = error -> error
  end
end
```

## Follow the compaction contract

`Pea.Compactor.compact/4` checks the return value of your
`c:Pea.Compactor.compact/3` before it records a `Pea.Session.Entry.Compaction`.

- **Return non-blank text.** The text replaces every entry before the
  compaction. A blank or non-string summary fails the turn with a `:compactor`
  error.
- **Return `:noop` when there is nothing to compact.** When the session has
  compacted before, the first entry is the previous `Pea.Session.Entry.Compaction`.
  Return `:noop` when it is the only entry.
- **Return `{:error, %Pea.Error{}}` on failure.** Pass an upstream
  `t:Pea.Error.t/0` through unchanged, or build one with
  `Pea.Error.new(:compactor, message: "...")`. The session records a
  `Pea.Session.Entry.Error` with `phase: "compact"` and ends the turn.
- **Declare your options in `c:Pea.Compactor.options/0`.** Return a
  `NimbleOptions` schema for the options your strategy reads from `opts`.

Refer to `Pea.Compactor` and `Pea.Compactor.Budget` for full API details.
