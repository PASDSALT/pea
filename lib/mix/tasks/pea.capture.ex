defmodule Mix.Tasks.Pea.Capture do
  @shortdoc "Captures a real streaming response for use as a test fixture"

  # Defined before the moduledoc so the doc can interpolate it and cannot drift
  # from it. Two groups: response identifiers, which make a capture traceable back
  # to one request, and account identifiers, which name the org that paid for it.
  # The second group is the one worth being careful about — Anthropic sends the
  # organization and workspace ids on every response, and a capture committed with
  # them in the terminal scrollback is a mistake nobody notices.
  #
  # A denylist of header names, and a provider outside this list is still covered
  # for the header that matters most: whatever `c:Pea.API.Provider.request_id/2`
  # reads is scrubbed by value as well.
  @scrubbed_headers [
    "x-amzn-requestid",
    "x-amzn-trace-id",
    "request-id",
    "x-request-id",
    "x-generation-id",
    "set-cookie",
    "anthropic-organization-id",
    "anthropic-workspace-id",
    "openai-organization",
    "openai-project",
    "x-codex-turn-state",
    "traceresponse",
    "cf-ray"
  ]

  @moduledoc """
  Sends one streaming request to a provider and writes the response bytes to disk.

  The bytes are written verbatim, undecoded. A provider's fixtures test reads them
  back through its decoder. `--decode` runs an existing capture through a
  provider's decoder and translator. `--dry-run` prints the request without
  sending it.

  A local Messages server (such as Splash) needs no credentials by default:

      mix pea.capture --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M
      mix pea.capture --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M \\
        --prompt "Write a haiku about recursion."
      mix pea.capture --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M --tools
      mix pea.capture --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M \\
        --base-url http://127.0.0.1:8081
      mix pea.capture --provider local_messages --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M --dry-run
      mix pea.capture --decode test/fixtures/llama_cpp_messages_haiku.sse \\
        --provider local_messages --model qwen3-1.7b
      mix pea.capture --decode test/fixtures/acme_haiku.sse --provider My.Acme

  A provider from a package works once that package is a dependency of the project
  running the task. Its credentials come from the project's runtime config,
  `config :pea, Pea.API.Acme, credentials:`:

      mix pea.capture --provider acme --model acme-haiku

  ## Options

    * `--provider` - required. The `Pea.API.Provider` module the request goes
      through, or that a decode is read as. A bare name (`local_messages`, or `acme`
      for a `Pea.API.Acme` on the code path) is camelized under `Pea.API`. A
      dotted name is taken as the module itself.
    * `--model` - the model id the service uses. Required for a capture.
      Optional for `--decode`, where it is the id the assembled message is stamped
      with.
    * `--prompt` - what to ask. Defaults to a short haiku request.
    * `--base-url` - where the service is, when it is not on the provider's default
      host. Used in the printed URL and the request.
    * `--tools` - send a tool declaration and a prompt that provokes a call, so the
      capture holds tool-call events.
    * `--out PATH` - where to write the response bytes. Defaults to
      `test/fixtures/<provider name>[_tools].<ext>`, with `.sse` for
      `text/event-stream`, `.json` for `application/json`, and `.bin` otherwise.
    * `--dry-run` - print the request URL and body and stop. Needs credentials
      and no server. Headers are not printed. Reads `c:Pea.API.Provider.request/3`.
    * `--decode PATH` - skip the network and run an existing capture through the
      provider's decoder and translator, one byte at a time. Prints the protocol
      events, the `Pea.API.Event`s, and the assembled message. A provider that does
      not speak the file's framing ends the run in `terminal: :error`.

  A capture is one `POST` with `max_tokens` at `#{Pea.Model.default_output_limit()}`, the default `Pea.Model.output_limit/1` gives.
  A `llama-server` slot smaller than that answers `exceed_context_size_error`, and
  the error body is printed in full.

  ## Scrubbing

  These headers are dropped from the printed list:
  #{Enum.join(@scrubbed_headers, ", ")}, plus the header the provider's
  `c:Pea.API.Provider.request_id/2` reads. Rate-limit headers are printed. The
  body is written as received, message id included. Credentials are never printed,
  error output included.
  """

  use Mix.Task

  alias Pea.{Message, Model}
  alias Pea.API.{Context, ToolDecl}

  @default_prompt "Write a haiku about recursion."
  @tool_prompt "What is the weather in Melbourne? Use the tool."

  @weather_tool ToolDecl.new(
                  "get_weather",
                  "Get the current weather for a city.",
                  %{
                    "type" => "object",
                    "properties" => %{"city" => %{"type" => "string"}},
                    "required" => ["city"]
                  }
                )

  @switches [
    prompt: :string,
    model: :string,
    provider: :string,
    base_url: :string,
    tools: :boolean,
    out: :string,
    dry_run: :boolean,
    decode: :string
  ]

  @impl Mix.Task
  def run(argv) do
    # Before the provider is resolved: a provider from a package is on the code
    # path only once the project is loaded, and `Mix.Pea.provider!/1` checks the
    # path rather than the loader.
    Mix.Task.run("app.start")
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    if path = opts[:decode] do
      decode_file(path, opts)
    else
      model = request_model!(opts)
      context = build_context(opts)

      if opts[:dry_run] do
        dry_run(context, model)
      else
        capture(context, model, opts)
      end
    end
  end

  # The model to send *to*: the provider the flag names, the id it was given, and
  # `--base-url` as the model's own option, which is the whole of a `t:Pea.Model.t/0`.
  # Nothing is read from a service first. Both flags are required: no provider has a
  # model to default to, since which ids a service serves is the service's own answer.
  defp request_model!(opts) do
    provider = Mix.Pea.provider!(opts[:provider])

    case opts[:model] do
      id when is_binary(id) and id != "" ->
        Model.new(provider, id, Keyword.take(opts, [:base_url]))

      _ ->
        Mix.raise(
          "--model is required: an id --provider #{opts[:provider]} serves. " <>
            "The service is the only party that knows which those are."
        )
    end
  end

  defp build_context(opts) do
    tools = if opts[:tools], do: [@weather_tool], else: []
    default_prompt = if opts[:tools], do: @tool_prompt, else: @default_prompt
    prompt = opts[:prompt] || default_prompt

    Context.new(
      system: "You are concise.",
      messages: [Message.user(prompt)],
      tools: tools
    )
  end

  # The request the capture would send, with nothing listening on `--base-url`.
  # Headers are not printed: they carry the credential.
  defp dry_run(context, %Model{provider: provider} = model) do
    %{url: url, body: body} = provider.request(context, model, credentials!(model))

    Mix.shell().info("provider: #{inspect(provider)}")
    Mix.shell().info("URL: " <> url)
    Mix.shell().info("\nBody:")
    Mix.shell().info(body)
  end

  defp credentials!(%Model{provider: provider} = model) do
    case provider.credentials(model) do
      {:ok, credentials} -> credentials
      {:error, error} -> Mix.raise(error.message)
    end
  end

  # Deliberately feeds the bytes one at a time. It is slow and it does not matter:
  # a whole-file feed would exercise none of the buffering, and this way the view
  # you are reading is produced by the same path a real socket takes.
  defp decode_file(path, opts) do
    bytes = File.read!(path)

    # The translator needs a model to stamp `model` and `provider` onto the message
    # it assembles, so a decode needs one even though no byte of the file depends on
    # it. `--model` supplies the id verbatim, which is also how a fixture captured
    # against an id Pea has never heard of gets decoded.
    provider = Mix.Pea.provider!(opts[:provider])
    model = %Model{id: opts[:model] || "#{provider.name()} (unnamed)", provider: provider}

    Mix.shell().info(
      "#{path}: #{byte_size(bytes)} bytes, " <>
        "provider #{inspect(provider.name())}, " <>
        "attributed to #{model.id}, fed one at a time through #{inspect(provider)}\n"
    )

    # The provider names its two collaborators; their modules are fixed for the whole
    # file, so they are threaded beside the accumulator rather than inside it.
    {decoder_module, decoder} = provider.decoder(model)
    {translator_module, translator} = provider.translator(model)
    modules = {decoder_module, translator_module}

    {protocol_events, events, {_decoder, translator}} =
      bytes
      |> chunks()
      |> Enum.reduce_while({[], [], {decoder, translator}}, &decode_chunk(&1, &2, modules))

    print_protocol_events(unbatch(protocol_events))
    print_events(unbatch(events))
    print_message(translator_module.finish(translator, nil))
  end

  defp chunks(bytes), do: for(<<byte <- bytes>>, do: <<byte>>)

  defp decode_chunk(chunk, acc, {decoder_module, translator_module}) do
    {protocol_events, events, {decoder, translator}} = acc

    case decoder_module.decode(decoder, chunk) do
      {:ok, decoded, decoder} ->
        {:cont,
         translate({protocol_events, events, {decoder, translator}}, decoded, translator_module)}

      # Whatever decoded *before* the failure is real, so it is shown and translated
      # rather than dropped — the same rule `Pea.API.Request` follows. And then the
      # reduce halts, also as a real request would: an eventstream failure leaves the
      # bad frame in the buffer, so carrying on would re-fail on every one of the
      # remaining bytes and bury the frames that did decode under one error line each.
      {:error, error, decoded, decoder} ->
        Mix.shell().error("decode failed: #{error.type} #{error.message}")

        {:halt,
         translate({protocol_events, events, {decoder, translator}}, decoded, translator_module)}
    end
  end

  defp translate({protocol_events, events, {decoder, translator}}, decoded, translator_module) do
    protocol_events = [decoded | protocol_events]

    case translator_module.translate(translator, decoded) do
      {:ok, emitted, translator} ->
        {protocol_events, [emitted | events], {decoder, translator}}

      {:error, error, translator} ->
        Mix.shell().error("translation failed: #{error.type} #{error.message}")
        {protocol_events, events, {decoder, translator}}
    end
  end

  # Batches are prepended and flattened once rather than appended per chunk: the bytes
  # are fed one at a time, so appending re-walked the whole accumulator once per byte
  # of the file.
  defp unbatch(batches), do: batches |> Enum.reverse() |> Enum.concat()

  # inspect/1 rather than a per-provider formatter: the two protocol event structs
  # are different shapes, and a task whose job is showing you exactly what arrived
  # should not be pretty-printing it into something that hides a field.
  defp print_protocol_events(protocol_events) do
    Mix.shell().info("#{length(protocol_events)} protocol event(s):")

    Enum.each(protocol_events, &Mix.shell().info("  #{inspect(&1)}"))
  end

  defp print_events(events) do
    Mix.shell().info("\n#{length(events)} event(s):")

    Enum.each(events, &Mix.shell().info("  #{inspect(&1)}"))
  end

  defp print_message({:message_end, stop_reason, message}) do
    Mix.shell().info("\nterminal: :message_end, stop_reason #{inspect(stop_reason)}")
    print_content(message)
  end

  defp print_message({:error, kind, message, error}) do
    Mix.shell().error("\nterminal: :error #{inspect(kind)} — #{error.type} #{error.message}")
    print_content(message)
  end

  defp print_content(message) do
    Enum.each(message.content, &Mix.shell().info("  #{inspect(&1)}"))

    case message.usage do
      nil -> Mix.shell().info("\nno usage reported")
      usage -> Mix.shell().info("\nusage: #{inspect(usage)}")
    end
  end

  defp capture(context, %Model{provider: provider} = model, opts) do
    credentials = credentials!(model)

    Mix.shell().info("POST via #{inspect(provider)}, model #{model.id}")

    {result, capture} = stream(context, model, credentials)

    report(result, capture, model)

    # Resolved after the response rather than before, because the extension is read
    # off the content-type the server answered with.
    write_raw(opts[:out] || default_path(provider, capture, opts), capture.body)
  end

  # The accumulator is just bytes plus status plus headers: no
  # decoding, for the reason given in the moduledoc.
  defp stream(context, %Model{provider: provider} = model, credentials) do
    acc = %{status: nil, headers: [], body: <<>>, chunks: 0}

    {status, acc} =
      provider.request(context, model, credentials)
      # credo:disable-for-next-line Credo.Check.Design.AliasUsage
      |> Pea.API.HTTP.stream(model.opts, acc, &accumulate/2)
      |> normalize()

    {status, acc}
  end

  defp accumulate({:status, status}, acc), do: {:cont, %{acc | status: status}}
  defp accumulate({:headers, headers}, acc), do: {:cont, %{acc | headers: headers}}

  defp accumulate({:data, data}, acc) do
    {:cont, %{acc | body: acc.body <> data, chunks: acc.chunks + 1}}
  end

  defp normalize({:ok, acc}), do: {:ok, acc}
  defp normalize({:error, error, acc}), do: {{:error, error}, acc}

  defp report(result, capture, model) do
    Mix.shell().info(
      "HTTP #{capture.status}, #{capture.chunks} chunk(s), #{byte_size(capture.body)} bytes"
    )

    for {name, value} <- capture.headers, not scrubbed?(name, value, capture.headers, model) do
      Mix.shell().info("  #{name}: #{value}")
    end

    case result do
      {:error, error} -> Mix.shell().error("\ntransport failure: #{error.type} #{error.message}")
      :ok -> :ok
    end

    if capture.status != 200 do
      # A non-200 body is plain JSON, not the streaming protocol, and it is small.
      # Printing it is the fastest route to a diagnosis — and an expired-token 403
      # is itself a fixture worth keeping.
      Mix.shell().error("\nerror body:\n#{capture.body}")
    end
  end

  # By name for the list above, and by value for the request id: whatever header the
  # provider reads it from is the one a provider outside the list would leak.
  defp scrubbed?(name, value, headers, %Model{provider: provider} = model) do
    String.downcase(name) in @scrubbed_headers or
      (value != nil and value == provider.request_id(model, headers))
  end

  defp write_raw(path, body) do
    path |> Path.dirname() |> File.mkdir_p!()
    File.write!(path, body)

    Mix.shell().info("\nwrote #{byte_size(body)} bytes to #{path}")
    Mix.shell().info("inspect the framing with:  xxd #{path} | head -20")
  end

  # The provider's persisted name, the flags, and an extension the response chose:
  # `.sse` is text and opening it in an editor is a reasonable thing to want to do,
  # while eventstream is binary and `.bin` says so.
  defp default_path(provider, capture, opts) do
    "test/fixtures/#{provider.name()}#{suffix(opts)}#{extension(capture.headers)}"
  end

  defp suffix(opts), do: if(opts[:tools], do: "_tools", else: "")

  defp extension(headers) do
    content_type =
      Enum.find_value(headers, "", fn {name, value} ->
        if String.downcase(name) == "content-type", do: String.downcase(value)
      end)

    cond do
      String.starts_with?(content_type, "text/event-stream") -> ".sse"
      String.starts_with?(content_type, "application/json") -> ".json"
      true -> ".bin"
    end
  end
end
