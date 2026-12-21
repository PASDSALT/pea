defmodule Pea.Compactor do
  @moduledoc """
  Behaviour and dispatch functions for session compaction strategies.

  A strategy replaces the active `Pea.Session.Context` with a single
  `Pea.Session.Entry.Compaction` entry:

    * `c:name/0` - strategy identifier stored on `Pea.Session.Entry.Compaction`.
    * `c:options/0` - `t:NimbleOptions.schema/0` for options passed in
      `{module, opts}`.
    * `c:should_compact?/3` - returns whether to compact before the next model
      call.
    * `c:compact/3` - produces the replacement text and optional `t:Pea.Usage.t/0`.

  ```elixir
  defmodule MyCompactor do
    @behaviour Pea.Compactor

    @impl true
    def name, do: "my_compactor"

    @impl true
    def options, do: [context_window: [type: :pos_integer, doc: "Context window in tokens."]]

    @impl true
    def should_compact?(context, _model, opts) do
      context
      |> Pea.Compactor.Budget.for_turn(opts)
      |> Pea.Compactor.Budget.over?()
    end

    @impl true
    def compact([], _model, _opts), do: :noop

    def compact(entries, _model, _opts) do
      {:ok, "\#{length(entries)} earlier entries were dropped", nil}
    end
  end

  {:ok, session} =
    Pea.start_session(
      compactor: {MyCompactor, context_window: 200_000},
      model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
    )
  ```

  ## Built-in strategies

    * `Pea.Compactor.Summary` - summarizes the active context with a model call.
    * `Pea.Compactor.SpillToFile` - writes the active context to a JSONL file in
      the session's environment and replaces it with a note pointing to the file.

  ## Context after compaction

  `Pea.Session.context/2` starts the active context at the latest
  `Pea.Session.Entry.Compaction` entry (rendered as a user message), followed by
  any entries appended after it.

  See [How to configure compaction](how-to-configure-compaction.md) and
  [How to write a compaction strategy](how-to-write-a-compaction-strategy.md).
  """

  alias Pea.Error
  alias Pea.Model
  alias Pea.Session.Context
  alias Pea.Session.Entry
  alias Pea.Usage

  @typedoc """
  Compaction strategy module or `{module, opts}` tuple, as passed to the
  `:compactor` option of `Pea.start_session/1`.
  """
  @type spec :: module() | {module(), keyword()}

  @doc """
  Returns the strategy identifier stored in `:strategy` on
  `Pea.Session.Entry.Compaction`.
  """
  @callback name() :: String.t()

  @doc """
  Returns the `t:NimbleOptions.schema/0` for options accepted in
  `{module, opts}` (or `[]` when the strategy takes no options).
  """
  @callback options() :: NimbleOptions.schema()

  @doc """
  Returns `true` when `context` should be compacted before the next model call.

  Receives the active `t:Pea.Session.Context.t/0`, the session's
  `t:Pea.Model.t/0`, and the options from the `t:spec/0`.
  """
  @callback should_compact?(Context.t(), Model.t(), keyword()) :: boolean()

  @doc """
  Compacts `entries`, the active context entries in `:seq` order.

  If the session has already compacted, the first element of `entries` is the
  latest `Pea.Session.Entry.Compaction`. `model` is the session's
  `t:Pea.Model.t/0`. `opts` is the keyword list from the `t:spec/0` (with `:env`
  added by `compact/4` when an environment is provided).

  Returns:

    * `{:ok, summary, usage}` - non-blank replacement text and any
      `t:Pea.Usage.t/0` spent producing it (or `nil`).
    * `:noop` - nothing to compact; the turn continues with `entries` unchanged.
    * `{:error, error}` - compaction failed with `t:Pea.Error.t/0`.
  """
  @callback compact([Entry.t()], Model.t(), keyword()) ::
              {:ok, String.t(), Usage.t() | nil}
              | :noop
              | {:error, Error.t()}

  @doc """
  Returns the strategy name for `compactor`.

  ## Examples

      iex> Pea.Compactor.name(Pea.Compactor.Summary)
      "summary"

      iex> Pea.Compactor.name({Pea.Compactor.SpillToFile, context_window: 4096})
      "spill_to_file"
  """
  @spec name(spec()) :: String.t()
  def name(compactor), do: module(compactor).name()

  @doc """
  Returns the `t:NimbleOptions.schema/0` for `compactor`.

  ## Examples

      iex> Keyword.keys(Pea.Compactor.options(Pea.Compactor.Summary))
      [:context_window, :reserve, :model, :prompt, :max_tokens]

      iex> Keyword.keys(Pea.Compactor.options({Pea.Compactor.SpillToFile, []}))
      [:context_window, :reserve, :dir, :env]
  """
  @spec options(spec()) :: NimbleOptions.schema()
  def options(compactor), do: module(compactor).options()

  @doc """
  Dispatches `c:should_compact?/3` to `compactor` with `context`, `model`, and
  `opts(compactor)`.

  ## Examples

      iex> context = Pea.Session.context([], session_id: "s1")
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Compactor.should_compact?({Pea.Compactor.Summary, context_window: 4096}, context, model)
      false
  """
  @spec should_compact?(spec(), Context.t(), Model.t()) :: boolean()
  def should_compact?(compactor, %Context{} = context, %Model{} = model),
    do: module(compactor).should_compact?(context, model, opts(compactor))

  @doc """
  Dispatches `c:compact/3` to `compactor` and validates the returned summary.

  When `env` is non-`nil`, puts `{:env, env}` into the strategy's options unless
  `:env` is already set. Returns `{:error, %Pea.Error{type: :compactor}}` if the
  strategy returns `{:ok, summary, usage}` where `summary` is not a non-blank
  string.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> Pea.Compactor.compact(Pea.Compactor.Summary, [], model)
      :noop
  """
  @spec compact(spec(), [Entry.t()], Model.t(), Pea.Env.t() | nil) ::
          {:ok, String.t(), Usage.t() | nil}
          | :noop
          | {:error, Error.t()}
  def compact(compactor, entries, %Model{} = model, env \\ nil) when is_list(entries) do
    case module(compactor).compact(entries, model, with_env(opts(compactor), env)) do
      {:ok, summary, usage} ->
        if is_binary(summary) and String.trim(summary) != "" do
          {:ok, summary, usage}
        else
          {:error, Error.new(:compactor, message: "the strategy returned a blank summary")}
        end

      :noop ->
        :noop

      {:error, %Error{}} = error ->
        error
    end
  end

  defp with_env(opts, nil), do: opts
  defp with_env(opts, env), do: Keyword.put_new(opts, :env, env)

  @doc """
  Extracts the strategy module from `compactor`.

  ## Examples

      iex> Pea.Compactor.module(Pea.Compactor.Summary)
      Pea.Compactor.Summary

      iex> Pea.Compactor.module({Pea.Compactor.Summary, context_window: 4096})
      Pea.Compactor.Summary
  """
  @spec module(spec()) :: module()
  def module({compactor, opts}) when is_atom(compactor) and is_list(opts), do: compactor
  def module(compactor) when is_atom(compactor), do: compactor

  @doc """
  Extracts the options keyword list from `compactor`, or `[]` when given a bare
  module.

  ## Examples

      iex> Pea.Compactor.opts({Pea.Compactor.Summary, context_window: 4096})
      [context_window: 4096]

      iex> Pea.Compactor.opts(Pea.Compactor.Summary)
      []
  """
  @spec opts(spec()) :: keyword()
  def opts({compactor, opts}) when is_atom(compactor) and is_list(opts), do: opts
  def opts(compactor) when is_atom(compactor), do: []
end
