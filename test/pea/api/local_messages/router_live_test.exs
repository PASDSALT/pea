defmodule Pea.API.LocalMessages.RouterLiveTest do
  # Interpolated into the moduledoc *and* into what `setup_all` raises, so the
  # instructions a reader is given cannot drift from the ones the assertions assume.
  @invocation """
  llama-server --models-dir ~/models --models-max 2 \\
    --jinja --port 8081 --no-warmup
  """

  # Interpolated for the same reason: the defaults a reader is told about are the ones
  # the requests use.
  @default_base_url "http://127.0.0.1:8081"
  @default_model_id "qwen3-1.7b"

  # llama-server's own default `--ctx-size`, which is what a child started from a
  # directory rather than a preset gets.
  @default_context_window 4096

  @moduledoc """
  Calls a real `llama-server`: one port, a model per request.

  Excluded by default and run explicitly:

      mix test --include llama_router

  ## `:llama_router`, not `:live`

  Its own tag, because the two kinds of live suite fail for unrelated reasons.
  `:live` means "needs cloud credentials and costs money"; this needs a process on
  localhost and costs nothing. A missing server reported as missing credentials would
  send a reader after cloud credentials, which cannot help.

  It also means the two are independently runnable, which matters more than it looks:
  this is the cheap suite, so it can be run on every change, and the reason to keep
  the expensive one out of that habit is exactly why they must not share a tag.

  ## The server, and why its invocation is in this file

      #{String.replace(String.trim(@invocation), "\n", "\n      ")}

  `--models-dir` is where it looks for GGUFs, and it also picks up whatever is in the
  local HuggingFace cache — so a machine that has ever run `llama-server -hf` has
  models here without putting any in that directory. Weights named on the command
  line with `-m` or `-hf` make the process serve those and route nothing, which is
  the one setup this suite cannot talk to; `setup_all` says so if it finds one.

  `--jinja` is what mounts `/v1/messages` on each child; without it the endpoint 404s
  and only `/v1/chat/completions` answers. `--models-max` bounds how many children
  stay resident, and the default is 4.

  `PEA_LLAMA_ROUTER_BASE_URL` overrides the address, and is read with
  `System.get_env/2` **directly** rather than through `Pea.Config`:
  `config/runtime.exs` guards its llama.cpp base URL on `config_env() != :test`, so
  the variable never reaches the test environment. Reading it through config here
  would look right and quietly do nothing.

  ## The suite names the model, because nothing asks the server

  `PEA_LLAMA_ROUTER_MODEL` is the id every request below sends, defaulting to
  `#{@default_model_id}`, and `PEA_LLAMA_ROUTER_CONTEXT_WINDOW` is how much room
  that model was started with, defaulting to `#{@default_context_window}`. Both are
  stated here rather than read off the server: Pea sends an id and the server routes
  on it, so a machine whose `--models-dir` holds something else names it, and a
  child started from a preset with its own `ctx-size` states that.

  An `--api-key` server is supported and wants the same value in
  `PEA_LOCAL_MESSAGES_API_KEY`, which `setup_all` says if it is missing.

  ## What only a real server can assert

  `FixturesTest` reads captured bytes twice, which settles the decoder. What it
  cannot settle is anything the server itself decides:

    * that the id named above is one this server **routes to and loads** — the first
      generation is that assertion, and a model needing a flag the server does not
      pass its children answers 500 `server_error`, `"model name=<id> failed to
      load"` rather than generating.
    * that an **id it cannot resolve** is refused with 400 `invalid_request_error`,
      rather than served by whatever child happened to be resident.
    * a **tool result accepted back**, against an id `llama-server` synthesised
      itself — bare characters with none of Anthropic's `toolu_` prefix, so a round
      trip that closes here closes on a shape only this server produces.
    * a **thinking block minted, stored and replayed**. Its signature arrives as the
      empty string rather than an opaque token, which is the case `Pea.Session`'s
      signature discipline had never been handed.
    * **usage exactness.** `message_delta` here carries `output_tokens` alone, where
      Anthropic's repeats every count, so an implementation merging whole objects
      reports zero input tokens against a real prompt and still passes offline.
    * a **401 from an `--api-key` server**, mapped to `:authentication_error` by the
      same decoder that reads a generation.
    * the **body builder's fix-ups rendered rather than refused** — the `<empty>`
      placeholder, id normalisation, tool-result collapsing. These look like they
      assert nothing, and they assert something different from their Anthropic
      counterparts: llama-server validates no body, so the risk is not a 400 but a
      chat template handed a shape it never asked for.

  `async: false`, and a five-minute timeout: a load is slower than a generation, and
  the model named above may be cold when this starts.
  """

  use ExUnit.Case, async: false

  @moduletag :llama_router

  # Loading weights off disk, not generating. config/test.exs sets 1s so the offline
  # suite fails fast, and a cold multi-gigabyte model needs minutes rather than
  # seconds.
  @moduletag timeout: 300_000

  alias Pea.{Content, Message, Session}
  alias Pea.API.{Context, Event, ToolDecl}
  alias Pea.API.LocalMessages.Credentials
  alias Pea.Session.{Entry, Recorder}

  @receive_timeout 300_000

  # Room for a reasoning model to think *and* answer. Whichever model this picks is
  # whatever is in `--models-dir`, and a Qwen3 spends a few hundred tokens deliberating
  # over "reply with one word" — at 200 the budget ran out mid-thought and the message
  # came back with a thinking block and no text, which reads like a routing fault and
  # is not one.
  @max_tokens 800

  @weather_tool ToolDecl.new(
                  "get_weather",
                  "Get the current weather for a city.",
                  %{
                    "type" => "object",
                    "properties" => %{"city" => %{"type" => "string"}},
                    "required" => ["city"]
                  }
                )

  setup_all do
    base_url = base_url()

    # A reachability check, and nothing more: whether this server can serve the id
    # below is a question the first generation asks. Two failures, two messages — a
    # server that did not answer is a different mistake from one that answered about
    # weights it was handed on the command line, and telling a reader to start a
    # process they already started is how they go looking in the wrong place.
    case get("/props") do
      {:ok, %{status: 200, body: body}} ->
        props = JSON.decode!(body)

        # Raising rather than skipping, the discipline every live suite here uses: a
        # skipped suite reports as a pass, and "--include llama_router was green"
        # would stop meaning a real server still answers.
        unless props["role"] == "router" do
          raise """
          The llama-server at #{base_url} answered /props without a "role" key, so it
          was given weights on the command line and serves only those. Restart it over
          a directory instead:

          #{@invocation}
          Set PEA_LLAMA_ROUTER_BASE_URL to reach one on another port.
          """
        end

        # The address, the timeout and the budget ride on the model, since the struct is
        # how a call is made. `:base_url` is the one that cannot be left off: a model
        # without it reaches whatever `Pea.Config` names rather than the server this
        # setup probed.
        %{
          base_url: base_url,
          model:
            Pea.Model.new(Pea.API.LocalMessages, model_id(),
              base_url: base_url,
              credentials: credentials(),
              receive_timeout: @receive_timeout,
              max_tokens: @max_tokens
            ),
          secured?: secured?()
        }

      other ->
        raise """
        The llama.cpp suite needs a llama-server on #{base_url}.

        #{inspect(other)}

        Start one with:

        #{@invocation}
        Then:

            mix test --include llama_router

        Set PEA_LLAMA_ROUTER_BASE_URL to reach a server on another port. If it was
        started with --api-key, put the same value in PEA_LOCAL_MESSAGES_API_KEY — a
        401 above is a key this suite does not have.
        """
    end
  end

  defp base_url, do: System.get_env("PEA_LLAMA_ROUTER_BASE_URL", @default_base_url)

  defp model_id, do: System.get_env("PEA_LLAMA_ROUTER_MODEL", @default_model_id)

  defp context_window do
    case System.get_env("PEA_LLAMA_ROUTER_CONTEXT_WINDOW") do
      nil -> @default_context_window
      value -> String.to_integer(value)
    end
  end

  # The key the server was started with, read off this shell by the suite itself: the
  # library reads no environment, and `config/runtime.exs` is guarded off in test.
  defp credentials do
    case System.get_env("PEA_LOCAL_MESSAGES_API_KEY") do
      key when is_binary(key) and key != "" -> %Credentials{token: key}
      _ -> %Credentials{token: nil}
    end
  end

  # The suite's own two lines of HTTP. Pea reaches one llama-server endpoint and it is
  # `/v1/messages`, so a GET of `/props` is this file's business rather than a call into
  # the code under test — and `Pea.API.Credentials.bearer/1` is used for the header so the key is
  # formatted in exactly the one place that formats it for a real request.
  defp get(path, credentials \\ credentials()) do
    :get
    |> Finch.build(base_url() <> path, Pea.API.Credentials.bearer(credentials))
    |> Finch.request(Pea.API.HTTP)
  end

  # Whether the server was started with `--api-key`, asked rather than configured: an
  # anonymous read either succeeds or comes back 401, and both are legitimate setups
  # that the failure test has to assert different things about.
  defp secured? do
    match?({:ok, %{status: 401}}, get("/props", %Credentials{token: nil}))
  end

  # `extra` is what one test adds to the model `setup_all` built — a wrong key, say —
  # and it goes on the struct, because the struct is where a call's options live.
  defp collect(model, context, extra \\ []) do
    Pea.API.collect(context, with_opts(model, extra), timeout: @receive_timeout)
  end

  defp with_opts(model, []), do: model
  defp with_opts(model, extra), do: %{model | opts: Keyword.merge(model.opts, extra)}

  defp drain(ref, acc \\ []) do
    receive do
      {:pea, ^ref, event} ->
        if Event.terminal?(event),
          do: Enum.reverse([event | acc]),
          else: drain(ref, [event | acc])
    after
      @receive_timeout ->
        flunk("no terminal event within #{@receive_timeout}ms; got #{length(acc)} events")
    end
  end

  describe "streaming a real generation" do
    test "the id this suite names is routed, loaded and answered, with no branch of its own",
         ctx do
      # The claim the request path rests on. `Pea.API.Messages.Body` writes `model`
      # from the model's id, and that is the field the server routes on — so nothing
      # between `Pea.API.stream/2` and the socket knows there is a proxy in the way.
      #
      # It is also where a model the server cannot start shows up: probed, a model
      # needing a flag the server does not pass its children answers 500 `server_error`,
      # `"model name=<id> failed to load"`. Point PEA_LLAMA_ROUTER_MODEL at one this
      # build can serve.
      context =
        Context.new(
          system: "You are concise.",
          messages: [Message.user("Reply with the single word: pong.")]
        )

      assert {:ok, message} = collect(ctx.model, context)

      # Checked before the text, so a budget that ran out is diagnosed as that rather
      # than as an answer the proxy lost.
      assert message.stop_reason == :stop, """
      The generation stopped at #{@max_tokens} tokens without finishing. If
      #{ctx.model.id} reasons at length, raise @max_tokens — a truncated answer has a
      thinking block and no text, which is not a failure of the routing.
      """

      assert Message.text(message) =~ ~r/pong/i
      assert message.provider == "local_messages"

      # The canonical name, which is the id that was sent.
      assert message.model == ctx.model.id
    end

    test "delivers text deltas that concatenate to the final message", ctx do
      context =
        Context.new(
          system: "You are concise.",
          messages: [Message.user("Write a haiku about falconry. Output only the haiku.")]
        )

      {:ok, stream} = Pea.API.stream(context, ctx.model)
      events = drain(stream.ref)

      assert {:message_end, stop_reason, message} = List.last(events)
      assert stop_reason in [:stop, :max_tokens]

      index = text_index(events)
      deltas = for {:text_delta, ^index, delta} <- events, do: delta

      assert deltas != [], "a real generation produced no text deltas"
      assert IO.iodata_to_binary(deltas) == Message.text(message)

      assert message.provider == "local_messages"
      assert message.model == ctx.model.id
    end

    test "request_id is nil, because there is no header", ctx do
      # `Pea.API.LocalMessages.request_id/2` returns nil for every response — probed, a 200
      # from this endpoint carries no `request-id` or vendor equivalent.
      context = Context.new(messages: [Message.user("Reply with the single word: pong.")])

      assert {:ok, message} = collect(ctx.model, context)

      assert message.request_id == nil
      assert Message.text(message) =~ ~r/pong/i
    end
  end

  describe "usage, merged key-wise rather than object-wise" do
    test "input survives a message_delta that reports only output", ctx do
      # The hazard the independent splitter found in the captures, now against a live
      # response. llama.cpp's `message_delta` carries `{output_tokens: N}` and nothing
      # else, where Anthropic's repeats every count — so a translator merging whole
      # objects would report `input: 0` here and pass the entire Anthropic suite.
      context =
        Context.new(
          messages: [Message.user("Count from 1 to 20, one number per line, nothing else.")]
        )

      assert {:ok, message} = collect(ctx.model, context)

      assert message.usage.input > 0, "input tokens were lost; usage may be merged object-wise"
      assert message.usage.output > 0

      # Free arrives as a number rather than as nil, which is what lets a mixed session
      # sum one local turn among cloud ones.
    end
  end

  describe "tool calls" do
    test "the model calls a declared tool and the arguments parse", ctx do
      events = tool_events(ctx.model)

      assert {:message_end, :tool_use, message} = List.last(events)
      assert [%Content.ToolCall{} = call] = Message.tool_calls(message)
      assert call.name == "get_weather"
      assert call.arguments["city"] =~ ~r/melbourne/i

      # The id llama-server synthesised. The template it renders has no id field, so
      # the server invents one — no `toolu_` prefix and no structure at all — and this
      # is the shape a round trip has to close on.
      assert is_binary(call.id) and call.id != ""
      refute String.starts_with?(call.id, "toolu_")
      assert call.id =~ ~r/^[A-Za-z0-9_-]+$/

      # Fragments on the wire, one parsed map at the end, against whatever splits this
      # tokeniser produced rather than the ones in the capture.
      fragments = for {:toolcall_delta, _index, fragment} <- events, do: fragment
      assert JSON.decode!(IO.iodata_to_binary(fragments)) == call.arguments
    end

    test "a tool result is accepted back on that id, closing the round trip", ctx do
      call = tool_call(ctx.model)

      context =
        Context.new(
          system: "You are concise.",
          tools: [@weather_tool],
          messages: [
            Message.user("What is the weather in Melbourne? Use the tool."),
            Message.assistant([call], []),
            Message.tool_result(call.id, call.name, ~s({"temp_c": 14, "conditions": "rain"}))
          ]
        )

      assert {:ok, message} = collect(ctx.model, context)

      # "Accepted" is not enough on its own, because this server renders whatever it is
      # given: the answer has to show the result reached the template rather than being
      # dropped into a slot the model never sees.
      assert Message.text(message) =~ ~r/14|rain/i
    end
  end

  describe "a thinking block, minted here and replayed out of storage" do
    @tag :tmp_dir
    test "survives a round trip through the session log", %{model: model, tmp_dir: tmp_dir} do
      question = Message.user("What is 17 times 3? Think first, then answer with the number.")

      assert {:ok, reasoned} = collect(model, Context.new(messages: [question]))

      blocks = thinking_blocks(reasoned)

      assert blocks != [], """
      #{model.id} produced no thinking block. Either it does not reason, or the child
      serving it was started without reasoning on — which is a `reasoning-format` key
      in the --models-preset INI, or a reasoning model in --models-dir.
      """

      [thinking | _rest] = blocks

      assert thinking.thinking =~ ~r/\S/
      refute thinking.redacted?

      # The new case, and why this test is here rather than in the fixture suite. Every
      # other provider's signature is an opaque non-empty token; `signature_delta` here
      # carries the empty string, so the block Pea stores is signature-less in a way
      # `Pea.Session`'s discipline had never been handed.
      assert thinking.signature in [nil, ""]

      path = Path.join(tmp_dir, "thinking.jsonl")
      asked = Entry.user_message(session_id: "s1", message: question)
      answered = Entry.assistant_message(session_id: "s1", seq: 1, message: reasoned)

      follow_up =
        Entry.user_message(
          session_id: "s1",
          seq: 2,
          message: Message.user("Now double that. Answer with the number only.")
        )

      :ok = Recorder.append(path, [asked, answered, follow_up])
      {:ok, entries} = Recorder.read(path)
      {:ok, ordered} = Session.Log.order(entries)

      # Read back off disk rather than reused from memory: the JSONL codec sits between
      # the block the server minted and the block that goes back on the wire, and an
      # empty signature is the value a codec is most likely to drop.
      assert [%Content.Thinking{} = stored] = Enum.flat_map(ordered, &stored_thinking/1)
      assert stored.thinking == thinking.thinking
      assert stored.signature == thinking.signature

      # And the server accepts it back. A provider that required a signature would
      # reject this turn, which is why the assertion is a request rather than a struct.
      context = ordered |> Session.context(system: "You are concise.") |> Session.to_api_context()

      assert {:ok, continued} = collect(model, context)
      assert Message.text(continued) =~ ~r/\S/
    end
  end

  describe "the body builder's fix-ups, rendered rather than refused" do
    # These assert that a request *succeeds*, and they mean something different from
    # their Anthropic counterparts. There, each pins the absence of a constraint the
    # API was documented as enforcing. Here llama-server validates nothing — a
    # malformed body returns 200 — so what is pinned is that the fix-ups Anthropic
    # *forced* on the shared body are still renderable by a chat template that never
    # asked for them. The failure mode is a 500 out of the template, or an answer
    # showing the model was handed something incoherent.

    test "an empty message survives, because <empty> is substituted", ctx do
      assert {:ok, _message} =
               collect(
                 ctx.model,
                 Context.new(messages: [Message.user([]), Message.user("Reply: OK.")])
               )

      assert {:ok, _message} =
               collect(
                 ctx.model,
                 Context.new(
                   messages: [Message.user([Content.text("")]), Message.user("Reply: OK.")]
                 )
               )
    end

    test "tool results split across contiguous messages are collapsed and accepted", ctx do
      context =
        Context.new(
          system: "You are concise.",
          tools: [@weather_tool],
          messages: [
            Message.user("Weather in both cities? Use the tool twice."),
            Message.assistant(
              [
                Content.tool_call("split_1", "get_weather", %{"city" => "Melbourne"}),
                Content.tool_call("split_2", "get_weather", %{"city" => "Sydney"})
              ],
              []
            ),
            Message.tool_result("split_1", "get_weather", ~s({"temp_c": 14})),
            Message.tool_result("split_2", "get_weather", ~s({"temp_c": 22}))
          ]
        )

      assert {:ok, message} = collect(ctx.model, context)
      assert Message.text(message) =~ ~r/14|22/
    end
  end

  describe "failures the server decides" do
    test "an id this server cannot resolve is invalid_request_error", ctx do
      # `llama-server` resolves the body's `model` field against what it can serve, so
      # an id nothing on the disk answers to is refused rather than served by whatever
      # child happened to be resident. Which is what makes sending an id and nothing
      # else safe: a wrong one fails loudly.
      bad = %{ctx.model | id: "no-such-model-anywhere"}

      assert {:error, error} =
               collect(bad, Context.new(messages: [Message.user("hi")]))

      assert error.type == :http
      assert error.status == 400
      assert error.provider_code == "invalid_request_error"
      assert error.message =~ "not found"
    end

    test "a wrong key is a 401 through the same decoder, unless no key is needed", ctx do
      # Two legitimate servers, and the difference is one flag. Branching rather than
      # tagging because whether `--api-key` was passed is a runtime fact, and asserting
      # only the secured half would silently pass on an unsecured server.
      result =
        collect(
          ctx.model,
          Context.new(messages: [Message.user("Reply with the single word: pong.")]),
          credentials: %Credentials{token: "not-the-key"}
        )

      if ctx.secured? do
        assert {:error, error} = result
        assert error.type == :http
        assert error.status == 401

        assert error.provider_code == "authentication_error",
               "a 401 from an --api-key server must map like any other 401; the fix " <>
                 "for a reader who sees this is to set PEA_LOCAL_MESSAGES_API_KEY"

        # The key must not appear anywhere in the error, detail included.
        refute inspect(error) =~ "not-the-key"
      else
        # Probed: an unsecured server ignores the header rather than rejecting an
        # unexpected one, which is what makes `credentials_required: false` safe.
        assert {:ok, _message} = result
      end
    end

    test "a prompt past the window is refused, or truncated, and either is recorded", ctx do
      # `exceed_context_size_error` is in neither cloud provider's vocabulary, and this
      # is the only place it is seen coming off a socket. The filler is sized off the
      # window the suite says the server was started with, since a preset can put that
      # anywhere from a few thousand tokens to a hundred thousand.
      words = div(context_window(), 4) + 1_000
      filler = String.duplicate("The quick brown fox jumps over the lazy dog. ", words)
      context = Context.new(messages: [Message.user(filler <> "\n\nHow many words was that?")])

      case collect(ctx.model, context) do
        {:error, error} ->
          assert error.type in [:context_overflow, :http, :server_error]
          assert error.status in [400, 413, 500]
          assert error.provider_code in ["exceed_context_size_error", "invalid_request_error"]

        {:ok, message} ->
          # Acceptable too: a build that truncates rather than refusing. Pinned so the
          # difference is recorded rather than rediscovered.
          assert message.stop_reason in [:max_tokens, :stop]
      end
    end
  end

  # The lowest text-block index in a stream: 0 on a plain answer, 1 when the model
  # thought first. Computed rather than assumed, because a reasoning model makes it
  # depend on the prompt.
  defp text_index(events) do
    events
    |> Enum.filter(&match?({:text_start, _index}, &1))
    |> Enum.map(&elem(&1, 1))
    |> Enum.min(fn -> 0 end)
  end

  defp thinking_blocks(%Message.Assistant{} = message) do
    Enum.filter(message.content, &match?(%Content.Thinking{}, &1))
  end

  defp stored_thinking(entry) do
    case Entry.message(entry) do
      %Message.Assistant{} = message -> thinking_blocks(message)
      _other -> []
    end
  end

  # One live generation whose only job is to produce a real tool call, id and all.
  defp tool_events(model) do
    context =
      Context.new(
        system: "You are concise. Use the tools you are given.",
        messages: [Message.user("What is the weather in Melbourne? Use the tool.")],
        tools: [@weather_tool]
      )

    {:ok, stream} = Pea.API.stream(context, model)
    events = drain(stream.ref)

    case List.last(events) do
      {:message_end, :tool_use, _message} -> events
      other -> flunk("the model answered without calling the tool: #{inspect(other)}")
    end
  end

  defp tool_call(model) do
    {:message_end, :tool_use, message} = model |> tool_events() |> List.last()
    [call | _rest] = Message.tool_calls(message)
    call
  end
end
