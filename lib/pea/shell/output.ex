defmodule Pea.Shell.Output do
  @moduledoc false
  # Accumulates bash command output, keeping the tail in memory and spilling the
  # full output to a file in the env when it exceeds `:max_bytes`.
  # `keep/2` appends a chunk, `result/1` finalizes the tail and metadata, and
  # `render/1` formats the output and footer notes.

  alias Pea.Env
  alias Pea.Tool.Spill

  @default_max_bytes 65_536
  @default_max_file_bytes 67_108_864

  # `bytes` is total bytes received; `chunks` holds the trailing chunks (`window`
  # bytes total). `trim/1` drops whole chunks while keeping `window > max` so
  # `shown/2` can inspect the byte just before the cut. `written` is bytes
  # written to the spill file.
  defstruct chunks: :queue.new(),
            window: 0,
            bytes: 0,
            max: @default_max_bytes,
            max_file: @default_max_file_bytes,
            path: nil,
            env: nil,
            sink: nil,
            written: 0

  @type t :: %__MODULE__{}

  @type result :: %{
          optional(atom()) => term(),
          output: String.t(),
          bytes: non_neg_integer(),
          truncated?: boolean(),
          replaced: non_neg_integer(),
          path: Path.t(),
          spilled?: boolean(),
          spill_error: term(),
          written: non_neg_integer()
        }

  @doc "Returns the default for `:max_bytes` or `:max_file_bytes`."
  @spec default(:max_bytes | :max_file_bytes) :: pos_integer()
  def default(:max_bytes), do: @default_max_bytes
  def default(:max_file_bytes), do: @default_max_file_bytes

  @doc """
  Returns an empty output accumulator.

  Requires `:path`. Accepts `:env` (defaults to `Pea.Env.Local.env("/")`),
  `:max_bytes`, and `:max_file_bytes`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      path: Keyword.fetch!(opts, :path),
      env: Keyword.get_lazy(opts, :env, fn -> Env.Local.env("/") end),
      max: Keyword.get(opts, :max_bytes, @default_max_bytes),
      max_file: Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)
    }
  end

  @doc """
  Returns the file path for a call, as `bash-<session id>-<tool call id>.log` in `dir`.

  `dir` defaults to `#{inspect(Spill.default_dir())}` when `nil`.
  """
  @spec path(Path.t() | nil, String.t() | nil, String.t() | nil) :: Path.t()
  def path(dir, session_id, tool_call_id) do
    Spill.path(dir, "bash", session_id, tool_call_id)
  end

  @doc "Returns the default spill directory (`#{inspect(Spill.default_dir())}`)."
  @spec default_dir() :: Path.t()
  defdelegate default_dir, to: Spill

  @doc "Adds one read."
  @spec keep(t(), binary()) :: t()
  # Ignore empty chunks so downstream code can assume every queued chunk is non-empty.
  def keep(%__MODULE__{} = output, ""), do: output

  def keep(%__MODULE__{} = output, chunk) when is_binary(chunk) do
    %{output | bytes: output.bytes + byte_size(chunk)}
    |> write(chunk)
    |> push(chunk)
    |> trim()
  end

  defp push(%{chunks: chunks} = output, chunk) do
    %{output | chunks: :queue.in(chunk, chunks), window: output.window + byte_size(chunk)}
  end

  # Drop whole chunks from the front while the remaining window still exceeds `max`.
  # Avoids slicing binaries during the run so sub-binaries don't pin large port chunks.
  defp trim(%{chunks: chunks} = output) do
    case :queue.peek(chunks) do
      {:value, chunk} ->
        if output.window - byte_size(chunk) > output.max do
          trim(%{
            output
            | chunks: :queue.drop(chunks),
              window: output.window - byte_size(chunk)
          })
        else
          output
        end

      :empty ->
        output
    end
  end

  # Spill file: created in `env` as soon as `bytes > max` (before `trim/1` drops
  # anything), writing all buffered chunks plus the new chunk. Subsequent chunks
  # are appended up to `max_file` bytes.
  defp write(%{sink: nil} = output, chunk) do
    if output.bytes > output.max,
      do: put(output, &Env.write/3, [held(output), chunk]),
      else: output
  end

  defp write(%{sink: :open} = output, chunk), do: put(output, &Env.append/3, chunk)
  defp write(output, _chunk), do: output

  defp put(output, fun, data) do
    room = output.max_file - output.written
    size = IO.iodata_length(data)

    {data, sink} =
      if size <= room,
        do: {data, :open},
        else: {binary_part(IO.iodata_to_binary(data), 0, room), :full}

    case fun.(output.env, output.path, data) do
      {:error, reason} -> %{output | sink: {:failed, reason}}
      _ok -> %{output | sink: sink, written: output.written + min(size, room)}
    end
  end

  @doc """
  Finalizes the buffered output and returns the decoded tail and metadata.
  """
  @spec result(t()) :: result()
  def result(%__MODULE__{} = output) do
    truncated? = output.bytes > output.max
    {kept, mid_line?} = shown(output, truncated?)
    {text, replaced} = text(kept, mid_line?)

    %{
      output: text,
      bytes: output.bytes,
      truncated?: truncated?,
      replaced: replaced,
      path: output.path,
      spilled?: output.sink != nil,
      spill_error: spill_error(output),
      written: output.written
    }
  end

  defp spill_error(%{sink: {:failed, reason}}), do: reason
  defp spill_error(_output), do: nil

  @doc """
  Formats a `result/1` map as the output text followed by any truncation, spill, and UTF-8 replacement notes.

  ## Examples

      iex> output = Pea.Shell.Output.new(path: "/tmp/bash-x.log")
      iex> Pea.Shell.Output.render(Pea.Shell.Output.result(Pea.Shell.Output.keep(output, "hi\\n")))
      "hi\\n"
  """
  @spec render(result()) :: String.t()
  def render(%{output: output} = result) do
    output <> truncation(result) <> spill(result) <> replacements(result)
  end

  defp truncation(%{truncated?: false}), do: ""

  defp truncation(%{output: output, bytes: bytes}) do
    Pea.Tool.truncation_note(byte_size(output), bytes, :last)
  end

  defp spill(%{spilled?: false}), do: ""

  defp spill(%{spill_error: nil, path: path, written: written, bytes: bytes})
       when written < bytes do
    "\n... the first #{written} of #{bytes} bytes of the output are in #{path} ...\n"
  end

  defp spill(%{spill_error: nil, path: path}) do
    "\n... the whole of the output is in #{path} ...\n"
  end

  defp spill(%{spill_error: reason, path: path}) do
    "\n... the whole of the output could not be written to #{path}: " <>
      "#{:file.format_error(reason)} ...\n"
  end

  defp replacements(%{replaced: 0}), do: ""

  defp replacements(%{replaced: n}) do
    "\n... #{n} byte(s) of output were not valid UTF-8 and were replaced ...\n"
  end

  # Takes the last `max` bytes and advances to the next line boundary unless the
  # cut already falls on a newline or the tail has only one line. Copies the result
  # so the sub-binary does not keep `window` alive.
  defp shown(output, false), do: {output |> held() |> IO.iodata_to_binary(), false}

  defp shown(%{max: max} = output, true) do
    window = output |> held() |> IO.iodata_to_binary()
    cut = byte_size(window) - max
    tail = binary_part(window, cut, max)

    {kept, mid_line?} =
      if :binary.at(window, cut - 1) == ?\n do
        {tail, false}
      else
        case :binary.split(tail, "\n") do
          [_partial, rest] when rest != "" -> {rest, false}
          _single_line -> {tail, true}
        end
      end

    {:binary.copy(kept), mid_line?}
  end

  defp held(%{chunks: chunks}), do: :queue.to_list(chunks)

  # If the cut landed mid-line, strip any leading UTF-8 continuation bytes caused by
  # slicing mid-codepoint so they aren't counted as invalid output. Any incomplete
  # sequence at the end came from the command itself, so replace it with `` and
  # count its bytes as replaced.
  defp text(bytes, mid_line?) do
    case Pea.Shell.decode(lead(bytes, mid_line?)) do
      {text, "", replaced} -> {text, replaced}
      {text, held, replaced} -> {text <> Pea.Shell.replacement(), replaced + byte_size(held)}
    end
  end

  defp lead(bytes, false), do: bytes

  defp lead(<<byte, rest::binary>>, true) when byte in 0x80..0xBF, do: lead(rest, true)
  defp lead(bytes, true), do: bytes
end
