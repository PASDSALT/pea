defmodule Pea.Session.Recorder do
  @moduledoc """
  Reads and appends `t:Pea.Session.Entry.t/0` logs as newline-delimited JSON
  (JSONL) files.

  Each entry is encoded with `Pea.Session.Codec.encode/1` and written as a
  single JSON object per line.

      entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      :ok = Pea.Session.Recorder.append(path, entry)
      {:ok, [read]} = Pea.Session.Recorder.read(path)
  """

  alias Pea.Session.Codec
  alias Pea.Session.Entry

  @typedoc """
  A failed line from `read/1` as `{line_number, reason}`.

  Line numbers are 1-based and include blank lines. `reason` is a
  `t:Pea.Session.Codec.DecodeError.t/0` when a JSON object fails entry
  decoding, `{:invalid_json, {:not_an_object, value}}` when a line decodes to a
  non-object JSON value, or `{:invalid_json, reason}` when `JSON.decode/1`
  fails.
  """
  @type problem :: {pos_integer(), Codec.DecodeError.t() | {:invalid_json, term()}}

  @doc """
  Appends `entries` (a single `t:Pea.Session.Entry.t/0` or a list) to the
  JSONL file at `path`.

  Creates the file if it does not exist, and writes a list of entries in a
  single `File.write/3` call. Does not create missing parent directories.

  ## Examples

      iex> path = Path.join(System.tmp_dir!(), "pea-recorder-append.jsonl")
      iex> File.rm(path)
      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Session.Recorder.append(path, [entry, entry])
      :ok
      iex> {:ok, entries} = Pea.Session.Recorder.read(path)
      iex> File.rm(path)
      iex> length(entries)
      2
  """
  @spec append(Path.t(), Entry.t() | [Entry.t()]) :: :ok | {:error, File.posix()}
  def append(path, entries) do
    File.write(path, lines(entries), [:append])
  end

  @doc """
  Encodes `entries` (a single `t:Pea.Session.Entry.t/0` or a list) into
  newline-terminated JSON lines as iodata.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> [line] = Pea.Session.Recorder.lines(entry)
      iex> line |> IO.iodata_to_binary() |> String.ends_with?("\\n")
      true
  """
  @spec lines(Entry.t() | [Entry.t()]) :: [iodata()]
  def lines(entries) do
    entries |> List.wrap() |> Enum.map(&[JSON.encode!(Codec.encode(&1)), "\n"])
  end

  @doc """
  Reads and decodes a JSONL session log file at `path`.

  Blank and whitespace-only lines are skipped. Returns:

    * `{:ok, entries}` when every non-blank line decodes cleanly, in file order.
    * `{:error, {problems, entries}}` when one or more lines fail to decode,
      returning both the `t:problem/0` list and the entries that did decode, in
      file order.
    * `{:error, posix}` when `File.read/1` fails (for example `{:error, :enoent}`).

  ## Examples

      iex> path = Path.join(System.tmp_dir!(), "pea-recorder-bad.jsonl")
      iex> File.write!(path, "{oops\\n")
      iex> {:error, {[{1, {:invalid_json, _}}], []}} = Pea.Session.Recorder.read(path)
      iex> File.rm(path)
      iex> Pea.Session.Recorder.read("no/such/log.jsonl")
      {:error, :enoent}
  """
  @spec read(Path.t()) ::
          {:ok, [Entry.t()]} | {:error, {[problem()], [Entry.t()]}} | {:error, File.posix()}
  def read(path) do
    with {:ok, contents} <- File.read(path) do
      contents
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {line, _number} -> String.trim(line) == "" end)
      |> Enum.reduce({[], []}, &read_line/2)
      |> result()
    end
  end

  # Accumulates {problems, entries}. Both are reversed, so both keep file order.
  defp read_line({line, number}, {problems, entries}) do
    case JSON.decode(line) do
      {:ok, map} when is_map(map) ->
        case Codec.decode(map) do
          {:ok, entry} -> {problems, [entry | entries]}
          {:error, error} -> {[{number, error} | problems], entries}
        end

      {:ok, other} ->
        {[{number, {:invalid_json, {:not_an_object, other}}} | problems], entries}

      {:error, reason} ->
        {[{number, {:invalid_json, reason}} | problems], entries}
    end
  end

  defp result({[], entries}), do: {:ok, Enum.reverse(entries)}
  defp result({problems, entries}), do: {:error, {Enum.reverse(problems), Enum.reverse(entries)}}
end
