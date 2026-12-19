defmodule Pea.Tool.Runner do
  @default_timeout 180_000
  @default_max_result_bytes 131_072

  @moduledoc """
  Runs a batch of tool calls under a temporary `Task.Supervisor`.

      context = Pea.Tool.Context.new(root: "/app", session_id: "s1", progress: self())

      Pea.Tool.Runner.run(calls, context,
        tools: [Pea.Tool.Read, {Pea.Tool.Bash, timeout: 60_000}]
      )
      #=> [%Pea.Message.ToolResult{tool_call_id: "c1", error?: false, ...}, ...]

  ## Options

    * `:tools` - required. Available tools (`[t:Pea.Tool.t/0]`).
    * `:timeout` - timeout per tool call in milliseconds. Defaults to `#{@default_timeout}`.
    * `:max_concurrency` - maximum concurrent calls. Defaults to
      `System.schedulers_online/0`. If any call in the batch resolves to a
      `:sequential` tool, the entire batch runs with concurrency `1`.
    * `:max_result_bytes` - maximum total text bytes per tool result. Defaults to
      `#{@default_max_result_bytes}`. When exceeded, the middle is cut on UTF-8
      character boundaries and the full text is written to
      `<tool>-result-<session id>-<tool call id>.log` in `:output_dir` inside the
      session's env.
    * `:output_dir` - directory in the env for spilled result files. Defaults to
      `#{inspect(Pea.Tool.Spill.default_dir())}`.
  """

  alias Pea.Content
  alias Pea.Env
  alias Pea.Message
  alias Pea.Tool
  alias Pea.Tool.Context
  alias Pea.Tool.Spill

  @doc """
  Executes `calls` and returns a `t:Pea.Message.ToolResult.t/0` for each, in call order.

  ## Examples

      iex> Pea.Tool.Runner.run([], Pea.Tool.Context.new(), tools: [])
      []
  """
  @spec run([Content.ToolCall.t()], Context.t(), keyword()) :: [Message.ToolResult.t()]
  def run(calls, context, opts \\ [])

  def run([], %Context{}, _opts), do: []

  def run(calls, %Context{} = context, opts) when is_list(calls) do
    index = index(Keyword.fetch!(opts, :tools))
    resolved = Enum.map(calls, &resolve(&1, index))
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    stream_opts = [
      ordered: true,
      timeout: timeout,
      on_timeout: :kill_task,
      max_concurrency: max_concurrency(resolved, opts)
    ]

    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      supervisor
      |> Task.Supervisor.async_stream_nolink(
        resolved,
        &run_one(&1, context, timeout, cap(opts)),
        stream_opts
      )
      |> Enum.zip(calls)
      |> Enum.map(fn
        {{:ok, result}, _call} ->
          result

        {{:exit, :timeout}, call} ->
          error_result(call, "#{call.name}: killed after #{timeout}ms without returning a result")

        {{:exit, reason}, call} ->
          error_result(call, "#{call.name} crashed: #{describe_exit(reason)}")
      end)
    after
      Supervisor.stop(supervisor)
    end
  end

  @doc """
  Builds error `t:Pea.Message.ToolResult.t/0` entries for `calls` when a batch exits with `reason`.

  ## Examples

      iex> call = Pea.Content.tool_call("c1", "read", %{})
      iex> [result] = Pea.Tool.Runner.unanswered([call], :killed)
      iex> {result.tool_call_id, result.error?, Pea.Message.text(result)}
      {"c1", true, "read: the tool run died before answering: :killed"}
  """
  @spec unanswered([Content.ToolCall.t()], term()) :: [Message.ToolResult.t()]
  def unanswered(calls, reason) when is_list(calls) do
    Enum.map(calls, fn call ->
      error_result(
        call,
        "#{call.name}: the tool run died before answering: #{describe_exit(reason)}"
      )
    end)
  end

  defp index(tools) when is_list(tools), do: Map.new(tools, &{Tool.name(&1), &1})

  defp resolve(%Content.ToolCall{} = call, index) do
    case Map.fetch(index, call.name) do
      {:ok, tool} -> {call, {:ok, tool}}
      :error -> {call, {:error, {:unknown_tool, call.name}}}
    end
  end

  defp run_one({call, {:ok, tool}}, context, timeout, cap) do
    context = %{
      context
      | tool_call_id: call.id,
        deadline: System.monotonic_time(:millisecond) + timeout,
        opts: Keyword.merge(context.opts, Tool.opts(tool))
    }

    Tool.module(tool)
    |> Tool.run(call.arguments, context)
    |> limit(cap, context)
  end

  defp run_one({call, {:error, {:unknown_tool, name}}}, _context, _timeout, _cap) do
    error_result(call, "no such tool: #{name}")
  end

  defp cap(opts) do
    %{
      max: Keyword.get(opts, :max_result_bytes, @default_max_result_bytes),
      dir: Keyword.get(opts, :output_dir)
    }
  end

  # When total text across all text blocks exceeds `max`, join them, cut the middle
  # on UTF-8 character boundaries, and replace the first text block with the truncated
  # text (preserving non-text blocks in place). Uses `<tool>-result` so a truncated
  # bash result does not overwrite bash's own spill file.
  defp limit(%Message.ToolResult{content: content} = result, %{max: max} = cap, context) do
    texts = for %Content.Text{text: text} <- content, do: text
    total = Enum.sum_by(texts, &byte_size/1)

    if total <= max do
      result
    else
      whole = IO.iodata_to_binary(texts)

      path =
        Spill.path(cap.dir, "#{result.tool_name}-result", context.session_id, result.tool_call_id)

      head = head(whole, div(max, 2))
      tail = tail(whole, max - div(max, 2))
      cut = total - byte_size(head) - byte_size(tail)
      text = head <> cut_note(cut, total) <> spill(context, path, whole) <> tail

      %{result | content: replace_texts(content, Content.text(text))}
    end
  end

  # Trim UTF-8 continuation bytes (`0b10xxxxxx`) at the cut boundary.
  defp head(text, size) do
    if size > 0 and continuation?(text, size),
      do: head(text, size - 1),
      else: binary_part(text, 0, size)
  end

  defp tail(text, size) do
    from = byte_size(text) - size

    if size > 0 and continuation?(text, from),
      do: tail(text, size - 1),
      else: binary_part(text, from, size)
  end

  defp continuation?(text, at),
    do: at < byte_size(text) and Bitwise.band(:binary.at(text, at), 0xC0) == 0x80

  defp cut_note(cut, total), do: "\n... #{cut} of #{total} bytes were cut from the middle ...\n"

  defp spill(context, path, whole) do
    case Env.write(Context.env(context), path, whole) do
      {:ok, _created_or_replaced} ->
        "... the whole of the result is in #{path} ...\n"

      {:error, reason} ->
        "... the whole of the result could not be written to #{path}: " <>
          "#{:file.format_error(reason)} ...\n"
    end
  end

  defp replace_texts(content, text) do
    {content, _placed?} =
      Enum.flat_map_reduce(content, false, fn
        %Content.Text{}, false -> {[text], true}
        %Content.Text{}, true -> {[], true}
        block, placed? -> {[block], placed?}
      end)

    content
  end

  defp max_concurrency(resolved, opts) do
    if sequential?(resolved) do
      1
    else
      Keyword.get(opts, :max_concurrency, System.schedulers_online())
    end
  end

  defp sequential?(resolved) do
    Enum.any?(resolved, fn
      {_call, {:ok, tool}} -> Tool.module(tool).execution_mode() == :sequential
      {_call, {:error, _reason}} -> false
    end)
  end

  defp describe_exit({exception, stacktrace})
       when is_exception(exception) and is_list(stacktrace) do
    "#{inspect(exception.__struct__)}: #{Exception.message(exception)}"
  end

  defp describe_exit({reason, stacktrace}) when is_list(stacktrace), do: inspect(reason)
  defp describe_exit(reason), do: inspect(reason)

  defp error_result(%Content.ToolCall{} = call, text) do
    Message.tool_result(call.id, call.name, text, error?: true)
  end
end
