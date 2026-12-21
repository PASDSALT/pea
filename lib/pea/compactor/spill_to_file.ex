defmodule Pea.Compactor.SpillToFile do
  @preamble "[earlier conversation moved to a file]"

  @default_dir "/tmp/pea"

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
    dir: [
      type: :string,
      default: @default_dir,
      doc: "Directory in `:env` where the JSONL spill file is written."
    ],
    env: [
      type: {:tuple, [:atom, :any]},
      doc: """
      `t:Pea.Env.t/0` used to write the file. `Pea.Compactor.compact/4` passes
      the session's environment automatically when unset. Defaults to
      `Pea.Env.Local.env("/")`.
      """
    ]
  ]

  @moduledoc """
  `Pea.Compactor` strategy that writes the active context to a JSONL file and
  replaces it with a note pointing to the file.

  `should_compact?/3` checks `Pea.Compactor.Budget.for_turn/2` against
  `:context_window` and `:reserve`. `compact/3` makes no model call: it encodes
  `entries` with `Pea.Session.Recorder.lines/1`, writes them to `path/2` via
  `Pea.Env.write/3`, and returns a note containing the entry count and path.

  ```elixir
  {:ok, session} =
    Pea.start_session(
      compactor: {Pea.Compactor.SpillToFile, context_window: 200_000},
      tools: [Pea.Tool.Read],
      model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
    )
  ```

  ## Options

  #{NimbleOptions.docs(@options)}

  ## Spill file and note

  `path/2` places the file at `<dir>/<session_id>-<digest>.jsonl`, where
  `<digest>` is the first 12 lowercase hex characters of the SHA-256 hash of
  `session_id` and each entry's `:seq`. The file can be read back with
  `Pea.Session.Recorder.read/1`.

  `compact/3` returns a note of the form:

      [earlier conversation moved to a file]

      12 earlier entries were removed from this conversation and written to
      /tmp/pea/s1-3f9a1c2b4d5e.jsonl, one JSON object per line. Nothing summarised
      them; the file holds what they said.
  """

  @behaviour Pea.Compactor

  alias Pea.Compactor.Budget
  alias Pea.Env
  alias Pea.Error
  alias Pea.Model
  alias Pea.Session.Context
  alias Pea.Session.Entry
  alias Pea.Session.Recorder
  alias Pea.Usage

  @doc "Returns `\"spill_to_file\"`."
  @impl Pea.Compactor
  @spec name() :: String.t()
  def name, do: "spill_to_file"

  @doc "Returns the `NimbleOptions` schema for `Pea.Compactor.SpillToFile`."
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
      iex> Pea.Compactor.SpillToFile.should_compact?(context, model, context_window: 2_000, reserve: 0)
      false
      iex> Pea.Compactor.SpillToFile.should_compact?(context, model, context_window: 1_000)
      true
  """
  @impl Pea.Compactor
  @spec should_compact?(Context.t(), Model.t(), keyword()) :: boolean()
  def should_compact?(%Context{} = context, _model, opts) do
    context |> Budget.for_turn(opts) |> Budget.over?()
  end

  @doc """
  Writes `entries` to `path(entries, opts)` in `opts[:env]` and returns the
  replacement note.

  Returns:

    * `{:ok, note, nil}` when the file is written.
    * `:noop` when `entries` is `[]` or contains only a single
      `Pea.Session.Entry.Compaction`.
    * `{:error, %Pea.Error{type: :compactor}}` when `Pea.Env.write/3` fails
      (`detail` includes `:path` and `:posix`).
  """
  @impl Pea.Compactor
  @spec compact([Entry.t()], Model.t(), keyword()) ::
          {:ok, String.t(), Usage.t() | nil} | :noop | {:error, Error.t()}
  def compact([], _model, _opts), do: :noop
  def compact([%Entry.Compaction{}], _model, _opts), do: :noop

  def compact(entries, _model, opts) when is_list(entries) and is_list(opts) do
    path = path(entries, opts)

    case Env.write(env(opts), path, Recorder.lines(entries)) do
      {:ok, _created_or_replaced} -> {:ok, note(entries, path), nil}
      {:error, posix} -> {:error, spill_failed(path, posix)}
    end
  end

  @doc """
  Returns the destination file path for a non-empty list of `entries`.

  Uses `opts[:dir]` (defaults to `#{inspect(@default_dir)}`) and a deterministic
  filename `<session_id>-<digest>.jsonl` derived from `session_id` and the `:seq`
  of each entry in `entries`.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> path = Pea.Compactor.SpillToFile.path([entry], dir: "/var/pea")
      iex> Path.dirname(path)
      "/var/pea"
      iex> path |> Path.basename() |> String.starts_with?("s1-")
      true
  """
  @spec path([Entry.t(), ...], keyword()) :: Path.t()
  def path([%{session_id: session_id} | _rest] = entries, opts) when is_list(opts) do
    Path.join(
      Keyword.get(opts, :dir, @default_dir),
      "#{session_id}-#{digest(session_id, entries)}.jsonl"
    )
  end

  defp spill_failed(path, posix) do
    Error.new(:compactor,
      message: "could not write #{path}: #{:file.format_error(posix)}",
      detail: %{path: path, posix: posix}
    )
  end

  defp note(entries, path) do
    """
    #{@preamble}

    #{length(entries)} earlier entries were removed from this conversation and written \
    to #{path}, one JSON object per line. Nothing summarised them; the file holds what \
    they said.
    """
    |> String.trim_trailing()
  end

  defp digest(session_id, entries) do
    :crypto.hash(:sha256, [session_id | Enum.map(entries, &"\n#{&1.seq}")])
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  defp env(opts), do: Keyword.get_lazy(opts, :env, fn -> Env.Local.env("/") end)
end
