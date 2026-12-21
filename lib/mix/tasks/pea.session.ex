defmodule Mix.Tasks.Pea.Session do
  @shortdoc "Runs a real agent turn and records its session log as a test fixture"

  # Defined before the moduledoc so the doc interpolates it and cannot drift from
  # it, the way `mix pea.capture` handles its scrubbed-header list. Anthropic
  # requires the budget to be below `max_tokens`, so the two are set together.
  @thinking_budget 1024

  @moduledoc """
  Drives `Pea.Core.step/2` against a real provider and writes the session log as a
  JSONL fixture.

  The log holds the `Pea.Session.Entry` structs of one tool-using turn, with the
  provider's own tool-call ids, thinking signatures, and usage. This task answers
  every tool call itself with a fixed sentence. Tool-call ids are real, so a test reading the fixture compares positions and names, not ids.

  A local Messages server (such as Splash) needs no credentials by default:

      mix pea.session --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M
      mix pea.session --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M --thinking

  A provider from a package works once that package is a dependency of the project
  running the task. Its credentials come from the project's runtime config,
  `config :pea, Pea.API.Acme, credentials:`:

      mix pea.session --provider acme --model acme-haiku \\
        --out test/fixtures/session_acme_tools.jsonl

  ## Options

    * `--provider` - required. A bare name for a provider under `Pea.API`
      (`local_messages`, or `acme` for a `Pea.API.Acme` on the code path), or the
      full module name of your own.
    * `--model` - required. The model id the service uses.
    * `--prompt` - the user message that starts the turn. Defaults to asking for two
      cities' weather, which produces a two-call batch.
    * `--thinking` - turn on extended thinking with a #{@thinking_budget}-token
      budget, as `"type" => "enabled"`. Off by default.
    * `--out PATH` - where to write the log. Defaults to
      `test/fixtures/session_<provider name>_tools.jsonl`.

  A file already at the path is removed first. A re-run can produce a turn of a
  different shape. Read the log before committing it:

      jq -r '"\\(.seq)\\t\\(.type)"' test/fixtures/session_*.jsonl
      jq 'select(.type == "assistant_message") | .message.content[].type' \\
        test/fixtures/session_*.jsonl
  """

  use Mix.Task

  alias Pea.API
  alias Pea.API.ToolDecl
  alias Pea.Core.State
  alias Pea.Session.{Entry, Recorder}
  alias Pea.{Core, Message, Session}

  @default_prompt "What is the weather in Melbourne and in Reykjavik? Use the tool for each."

  @weather_tool ToolDecl.new(
                  "get_weather",
                  "Get the current weather for a city.",
                  %{
                    "type" => "object",
                    "properties" => %{"city" => %{"type" => "string"}},
                    "required" => ["city"]
                  }
                )

  # Whatever city was asked about. See the moduledoc: the provider's half of this
  # fixture is real and this half is not.
  @tool_answer "17 degrees and raining."

  # Enough for two tool calls, a thinking block and a two-city answer, and short
  # enough that a model which starts an essay stops quickly. Above
  # `@thinking_budget`, which Anthropic requires.
  @max_tokens 2048

  # Per-chunk rather than per-request, matching the live suites: the ceiling on how
  # long the socket may go quiet mid-generation.
  @receive_timeout 60_000

  @thinking %{"type" => "enabled", "budget_tokens" => @thinking_budget}

  @switches [
    provider: :string,
    model: :string,
    prompt: :string,
    thinking: :boolean,
    out: :string
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    Mix.Task.run("app.start")

    model = request_model!(opts)
    path = opts[:out] || default_path(model)
    session_id = Pea.Session.new_id()

    # A fixture recorder makes one attempt per call, and a turn that broke is worth
    # recording as it broke.
    state = State.new(session_id: session_id, tools: [@weather_tool], model: model)

    # `Recorder.append/2` appends, so a stale fixture at this path would leave two
    # sessions in one file and `Pea.Session.Log.order/1` would refuse it. A missing
    # file is the normal case and anything else is worth stopping for — a directory,
    # or a permission problem that would otherwise surface as a half-written log.
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> Mix.raise("could not replace #{path}: #{:file.format_error(reason)}")
    end

    Mix.shell().info("recording #{session_id} to #{path}")

    drive(state, {:user_message, Message.user(opts[:prompt] || @default_prompt)}, path)

    report(path)
  end

  # An interpreter for the core, as sixty lines with no process in it. One input
  # goes in, its effects are carried out, and whichever effect produces an answer
  # decides the next input — which is the whole shape of the loop, written out
  # once against a real provider.
  defp drive(state, input, path) do
    {effects, state} = Core.step(state, input)

    case Enum.flat_map(effects, &carry_out(&1, state, path)) do
      [] -> Mix.raise("the core produced no next input and did not halt: #{inspect(effects)}")
      [{:halt, reason}] -> Mix.shell().info("halted: #{inspect(reason)}")
      [next] -> drive(state, next, path)
    end
  end

  # Every effect is carried out, in the order the core listed them, which is the
  # contract `Pea.Core.Effect` states. `:emit` answers with nothing and the other
  # three each answer with the next input, so a step that somehow produced two of
  # them fails the `case` above rather than quietly having one of them dropped.
  defp carry_out({:emit, entries}, _state, path) do
    :ok = Recorder.append(path, entries)

    []
  end

  defp carry_out(:call_model, state, _path) do
    api_context = state |> State.context() |> Session.to_api_context()

    Mix.shell().info("  calling with #{length(api_context.messages)} message(s)")

    [{:model_result, collect!(api_context, State.model(state))}]
  end

  defp carry_out({:run_tools, calls}, _state, _path) do
    Mix.shell().info("  running #{Enum.map_join(calls, ", ", & &1.name)}")

    [{:tool_results, Enum.map(calls, &Message.tool_result(&1.id, &1.name, @tool_answer))}]
  end

  defp carry_out({:halt, reason}, _state, _path), do: [{:halt, reason}]

  # Both ways a stream can end are one `:model_result`, which is `Pea.Core`'s note on
  # why there is one input rather than two — so a failed generation is returned rather
  # than raised on: a turn that broke is worth a fixture too. What has no partial
  # message produced no turn to record, so it stops here.
  #
  # `collect/3` is `stream/2` plus `await/2`, and the timeout is its own option rather
  # than the model's.
  defp collect!(%API.Context{} = context, model) do
    case Pea.API.collect(context, model, timeout: @receive_timeout) do
      {:ok, message} ->
        message

      {:error, error} ->
        Mix.shell().error("  the generation failed: #{error.message}")

        error.partial || Mix.raise("nothing was generated: #{error.message}")
    end
  end

  # The command line carries `--provider` as a string and Pea takes the provider
  # module; `Mix.Pea.provider!/1` is the bridge. Both flags are required: Pea names
  # a model with the provider and the id together, and neither has a default to fall
  # back on. The call's options go on the model with them.
  defp request_model!(opts) do
    provider = Mix.Pea.provider!(opts[:provider])

    case opts[:model] do
      id when is_binary(id) and id != "" -> Pea.Model.new(provider, id, model_opts(opts))
      _ -> Mix.raise("--model is required: the id #{opts[:provider]} serves")
    end
  end

  # One flag, one option, on every provider: where `:thinking` lands on the wire is
  # each provider's body builder's to know.
  defp model_opts(opts) do
    base = [max_tokens: @max_tokens]

    if opts[:thinking], do: base ++ [thinking: @thinking], else: base
  end

  defp default_path(model), do: "test/fixtures/session_#{model.provider.name()}_tools.jsonl"

  # The log, read back the way a test reads it. A run that wrote a broken log
  # fails here.
  defp report(path) do
    {:ok, entries} = Recorder.read(path)
    {:ok, ordered} = Session.Log.order(entries)

    Mix.shell().info("\n#{length(ordered)} entries:")

    for entry <- ordered do
      Mix.shell().info("  #{entry.type}\t#{detail(entry)}")
    end
  end

  defp detail(%Entry.AssistantMessage{message: message}) do
    calls = Enum.map(Message.tool_calls(message), &"#{&1.name} #{inspect(&1.arguments)}")

    Enum.join(
      [
        "#{inspect(message.stop_reason)} #{inspect(Enum.map(message.content, & &1.type))}" | calls
      ],
      "\n    "
    )
  end

  defp detail(%Entry.ToolResult{} = entry),
    do: "#{entry.name} -> #{Enum.map_join(entry.content, " ", &block_detail/1)}"

  defp detail(%Entry.UserMessage{message: message}), do: inspect(Message.text(message))
  defp detail(%Entry.Error{} = entry), do: "#{entry.phase}: #{entry.error.message}"
  defp detail(%Entry.Compaction{} = entry), do: entry.strategy

  # This task never writes one — it has no way to interrupt itself — but it will read
  # a log a session wrote, and every clause list over the entry kinds here is total,
  # so a kind this one does not know fails loudly instead of printing a blank line.
  defp detail(%Entry.Interruption{}), do: ""

  defp detail(%Entry.Notification{} = entry) do
    "#{entry.source}: #{inspect(Message.text(Message.user(entry.content)))}"
  end

  defp block_detail(%Pea.Content.Text{text: text}), do: inspect(text)

  defp block_detail(%Pea.Content.Image{} = image),
    do: "[image #{image.mime_type}, #{byte_size(image.data)} bytes]"

  defp block_detail(block), do: "[#{block.type}]"
end
