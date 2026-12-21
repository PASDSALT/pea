defmodule Pea.Compactor.Summary do
  @max_tokens 16_000

  # Percentage of entries kept on the first attempt and on each overflow retry.
  @fits [100, 70, 50, 35]

  @inherited [
    :base_url,
    :region,
    :credentials,
    :receive_timeout
  ]

  @preamble "[summary of earlier conversation]"

  @options [
    context_window: [
      type: :pos_integer,
      doc: """
      Context window size in tokens. When omitted, `should_compact?/3` always
      returns `false`.
      """
    ],
    reserve: [
      type: :non_neg_integer,
      doc: """
      Tokens reserved below `:context_window`. `should_compact?/3` returns
      `true` when measured usage exceeds `:context_window - :reserve`. Defaults
      to `div(context_window, 5)`.
      """
    ],
    model: [
      type: {:struct, Pea.Model},
      doc: """
      `t:Pea.Model.t/0` used for the summary call. Keeps all options set on the
      struct, except `:max_tokens` is overridden by `:max_tokens`. Defaults to
      `summary_model/2` of the session model.
      """
    ],
    prompt: [
      type: :string,
      doc: "System prompt for the summary call. Defaults to `default_prompt/0`."
    ],
    max_tokens: [
      type: :pos_integer,
      default: @max_tokens,
      doc: """
      Maximum output tokens for the summary call. If the response stops with
      `stop_reason: :max_tokens`, `compact/3` retries once at twice this limit.
      """
    ]
  ]

  @moduledoc """
  `Pea.Compactor` strategy that summarizes the active context with a model call.

  `should_compact?/3` checks `Pea.Compactor.Budget.for_turn/2` against
  `:context_window` and `:reserve`. `compact/3` renders all active entries
  (including any leading `Pea.Session.Entry.Compaction`) for `:summarization`,
  calls the model via `text/3`, and prepends `preamble/0` to the returned text.

  ```elixir
  {:ok, session} =
    Pea.start_session(
      compactor: {Pea.Compactor.Summary, context_window: 200_000},
      model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
    )
  ```

  ## Options

  #{NimbleOptions.docs(@options)}

  ## Request format

  `context/2` renders `entries` with `Pea.Session.to_api_context/2` using the
  `:summarization` target, sets `:system` to `:prompt`, sets `:tools` to `[]`,
  and appends a user message asking the model to summarize the conversation.
  `compact/3` returns `preamble() <> "\\n\\n" <> summary`.

  ## Summary model

  When `:model` is not configured, `compact/3` builds the request model with
  `summary_model/2`, which keeps only the session model's `inherited/0` options
  (dropping inference options such as `:thinking` and `:temperature`) and sets
  `:max_tokens`.

  When `:model` is configured, all options on that `t:Pea.Model.t/0` are
  preserved except `:max_tokens`:

  ```elixir
  summarizer =
    Pea.Model.new(Pea.API.Anthropic, "claude-opus-5-5",
      extra_body: %{"output_config" => %{"effort" => "low"}}
    )

  compactor: {Pea.Compactor.Summary, context_window: 200_000, model: summarizer}
  ```
  """

  @behaviour Pea.Compactor

  alias Pea.API
  alias Pea.Compactor.Budget
  alias Pea.Error
  alias Pea.Message
  alias Pea.Model
  alias Pea.Session
  alias Pea.Session.Context
  alias Pea.Session.Entry
  alias Pea.Usage

  @system """
  You are writing a handoff summary of a conversation between a user and an \
  assistant. Another instance of the assistant will continue the work from your \
  summary alone, without the original conversation.

  The conversation may open with an earlier summary. Update it: keep what it \
  records, move finished work to Done, and add what happened since. Newer \
  information wins.

  Use exactly these sections:

  ## Goal
  What the user asked for, in their terms.

  ## Constraints and facts
  Requirements, user preferences, and facts learned about the environment and \
  tools, including what does not work.

  ## Progress
  ### Done
  ### In progress
  ### Blocked

  ## Decisions
  Choices made, and the reason for each.

  ## Next steps
  The next actions, in order. Include any request from the user that is not \
  answered yet.

  ## Files
  Files read and files changed, with their paths.

  Preserve exact file paths, identifiers, commands and error messages. Do not \
  continue the conversation, answer open questions, or offer advice. Output only \
  the summary.
  """

  @instruction "Summarise the conversation above, as instructed."

  @doc "Returns `\"summary\"`."
  @impl Pea.Compactor
  @spec name() :: String.t()
  def name, do: "summary"

  @doc "Returns the `NimbleOptions` schema for `Pea.Compactor.Summary`."
  @impl Pea.Compactor
  @spec options() :: NimbleOptions.schema()
  def options, do: @options

  @doc """
  Returns `true` when measured token usage in `context` exceeds
  `opts[:context_window] - opts[:reserve]`, or `false` when `:context_window` is
  unset.

  Delegates to `Pea.Compactor.Budget.for_turn/2` and
  `Pea.Compactor.Budget.over?/1`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> usage = Pea.Usage.new(input: 1_500)
      iex> message = Pea.Message.assistant([Pea.Content.text("ok")], usage: usage)
      iex> entry = Pea.Session.Entry.assistant_message(session_id: "s1", message: message)
      iex> context = Pea.Session.context([entry])
      iex> Pea.Compactor.Summary.should_compact?(context, model, context_window: 2_000, reserve: 0)
      false
      iex> Pea.Compactor.Summary.should_compact?(context, model, context_window: 1_000)
      true
  """
  @impl Pea.Compactor
  @spec should_compact?(Context.t(), Model.t(), keyword()) :: boolean()
  def should_compact?(%Context{} = context, _model, opts) do
    context |> Budget.for_turn(opts) |> Budget.over?()
  end

  @doc """
  Returns the header line prepended to every summary returned by `compact/3`.

  ## Examples

      iex> Pea.Compactor.Summary.preamble()
      "[summary of earlier conversation]"
  """
  @spec preamble() :: String.t()
  def preamble, do: @preamble

  @doc """
  Returns the `t:Pea.Model.t/0` option keys retained from the session model by
  `summary_model/2`.

  ## Examples

      iex> Pea.Compactor.Summary.inherited()
      [:base_url, :region, :credentials, :receive_timeout]
  """
  @spec inherited() :: [atom()]
  def inherited, do: @inherited

  @doc """
  Returns the default system prompt used when `:prompt` is not given.
  """
  @spec default_prompt() :: String.t()
  def default_prompt, do: @system

  @doc false
  @spec instruction() :: String.t()
  def instruction, do: @instruction

  @doc """
  Returns `model` with `model.opts` filtered to `inherited/0` and `:max_tokens`
  set to `max_tokens` (defaults to `#{@max_tokens}`).

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", thinking: 2048)
      iex> summary = Pea.Compactor.Summary.summary_model(model)
      iex> {summary.id, summary.opts}
      {"qwen3-8b", [max_tokens: 16_000]}
  """
  @spec summary_model(Model.t(), pos_integer()) :: Model.t()
  def summary_model(%Model{opts: opts} = model, max_tokens \\ @max_tokens) do
    %{model | opts: opts |> Keyword.take(@inherited) |> Keyword.put(:max_tokens, max_tokens)}
  end

  @doc """
  Builds the `t:Pea.API.Context.t/0` sent to the model when summarizing a
  non-empty list of `entries`.

  Renders `entries` with `Pea.Session.to_api_context/2` for `:summarization`,
  sets `:system` to `prompt` (defaults to `default_prompt/0`), leaves `:tools`
  empty, and appends the trailing user instruction message.

  ## Examples

      iex> entries = [
      ...>   Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("ask")),
      ...>   Pea.Session.Entry.assistant_message(
      ...>     session_id: "s1", seq: 1,
      ...>     message: Pea.Message.assistant([Pea.Content.text("answer")], [])
      ...>   )
      ...> ]
      iex> context = Pea.Compactor.Summary.context(entries)
      iex> Enum.map(context.messages, & &1.role)
      [:user, :assistant, :user]
      iex> context.tools
      []
  """
  @spec context([Entry.t(), ...], String.t()) :: API.Context.t()
  def context([entry | _rest] = entries, prompt \\ @system) do
    Context.new(session_id: entry.session_id, entries: entries, system: prompt)
    |> Session.to_api_context(:summarization)
    |> API.Context.append(instruction_message())
  end

  @doc """
  Calls `model` with `context(entries, prompt)` and returns the trimmed summary
  text and usage.

  Returns:

    * `{:ok, text, usage}` - trimmed text from the assistant message (`""` if
      the response contained no text) and its `t:Pea.Usage.t/0`.
    * `{:error, %Pea.Error{type: :compactor}}` - the response stopped with
      `stop_reason: :max_tokens` (`detail` includes `:model`, `:max_tokens`,
      `stop_reason: :max_tokens`, and `:usage`).
    * `{:error, %Pea.Error{type: :context_overflow}}` - the request exceeded the
      model's context window.
    * `{:error, %Pea.Error{}}` - any other API error from `Pea.API.collect/2`.

  ## Options

    * `:prompt` - system prompt string. Defaults to `default_prompt/0` when
      omitted or `nil`.
  """
  @spec text([Entry.t(), ...], Model.t(), keyword()) ::
          {:ok, String.t(), Usage.t() | nil} | {:error, Error.t()}
  def text([_entry | _rest] = entries, %Model{} = model, opts \\ []) do
    prompt = Keyword.get(opts, :prompt) || @system

    case API.collect(context(entries, prompt), model) do
      {:ok, %Message.Assistant{stop_reason: :max_tokens} = message} ->
        {:error, cut_off(model, message.usage)}

      {:ok, %Message.Assistant{stop_reason: :context_overflow}} ->
        {:error, Error.new(:context_overflow, message: "the summary request was too long")}

      {:ok, message} ->
        {:ok, String.trim(Message.text(message)), message.usage}

      {:error, %Error{}} = error ->
        error
    end
  end

  @doc """
  Summarizes `entries` into a single message prefixed with `preamble/0`.

  Selects `opts[:model]` when given or `summary_model/2` of `model` otherwise,
  and sets `:max_tokens` on the chosen model from `opts[:max_tokens]` (default
  `#{@max_tokens}`).

  Retries:

    * If `text/3` stops at `:max_tokens`, retries once with `2 * max_tokens`.
    * If `text/3` fails with `:context_overflow`, drops the oldest entries and
      retries with the newest 70%, then 50%, then 35% of `entries` (at least 1
      entry). Any leading `Pea.Session.Entry.Compaction` entry is kept in front,
      followed by a user message noting how many entries were omitted.

  Returns:

    * `{:ok, summary, usage}` - `preamble() <> "\\n\\n" <> text` and the call's
      `t:Pea.Usage.t/0`.
    * `:noop` - `entries` is `[]` or contains only a single
      `Pea.Session.Entry.Compaction`.
    * `{:error, %Pea.Error{type: :compactor}}` - the model returned empty/blank
      text, or stopped at `:max_tokens` on both attempts.
    * `{:error, %Pea.Error{type: :context_overflow}}` - even the 35% retry
      exceeded the context window.
    * `{:error, %Pea.Error{}}` - any other error from `text/3`.
  """
  @impl Pea.Compactor
  @spec compact([Entry.t()], Model.t(), keyword()) ::
          {:ok, String.t(), Usage.t() | nil} | :noop | {:error, Error.t()}
  def compact([], _model, _opts), do: :noop
  def compact([%Entry.Compaction{}], _model, _opts), do: :noop

  def compact(entries, %Model{} = model, opts) when is_list(entries) and is_list(opts) do
    fit(entries, model, opts, @fits)
  end

  defp fit(entries, model, opts, [percent | rest]) do
    case capped(fitted(entries, percent), model, opts) do
      {:error, %Error{type: :context_overflow}} when rest != [] ->
        fit(entries, model, opts, rest)

      result ->
        result
    end
  end

  defp capped(entries, model, opts) do
    max_tokens = Keyword.get(opts, :max_tokens, @max_tokens)

    case summarize(entries, model, opts, max_tokens) do
      {:error, %Error{detail: %{stop_reason: :max_tokens}}} ->
        summarize(entries, model, opts, max_tokens * 2)

      result ->
        result
    end
  end

  defp fitted(entries, 100), do: entries

  defp fitted([%Entry.Compaction{} = earlier | rest], percent),
    do: [earlier | newest(rest, percent)]

  defp fitted(entries, percent), do: newest(entries, percent)

  defp newest([entry | _rest] = entries, percent) do
    count = length(entries)
    kept = max(div(count * percent, 100), 1)

    omitted =
      Entry.user_message(
        session_id: entry.session_id,
        message:
          Message.user("[#{count - kept} earlier entries were left out to fit the window]",
            timestamp: nil
          )
      )

    [omitted | Enum.take(entries, -kept)]
  end

  defp summarize(entries, session_model, opts, max_tokens) do
    model = call_model(session_model, opts, max_tokens)

    case text(entries, model, opts) do
      {:ok, "", _usage} -> {:error, blank_summary(model)}
      {:ok, summary, usage} -> {:ok, @preamble <> "\n\n" <> summary, usage}
      {:error, %Error{}} = error -> error
    end
  end

  defp call_model(session_model, opts, max_tokens) do
    case Keyword.get(opts, :model) do
      nil -> summary_model(session_model, max_tokens)
      %Model{} = model -> %{model | opts: Keyword.put(model.opts, :max_tokens, max_tokens)}
    end
  end

  defp cut_off(%Model{id: id} = model, usage) do
    max_tokens = Model.output_limit(model)

    Error.new(:compactor,
      message: "the summary stopped at max_tokens (#{max_tokens})",
      detail: %{model: id, max_tokens: max_tokens, stop_reason: :max_tokens, usage: usage}
    )
  end

  defp blank_summary(%Model{id: id}) do
    Error.new(:compactor,
      message: "the summarising model answered with no text",
      detail: %{model: id}
    )
  end

  defp instruction_message, do: Message.user(@instruction, timestamp: nil)
end
