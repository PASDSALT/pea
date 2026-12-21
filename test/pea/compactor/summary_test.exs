defmodule Pea.Compactor.SummaryTest do
  @moduledoc """
  The request a summarising strategy sends, and what it does with the answer.

  Exercised against `Pea.API.LoopbackServer` rather than a double: what these tests
  assert is the *request* — that the system prompt is the summariser's, that a closing
  instruction is appended, that the session's `:max_tokens` and `:thinking` do not
  ride along unless the strategy's own `:model` carries them — and a mock installed
  above the wire would be asserting the same code that built the assertion. The request comes back off the socket, so the body checked
  here is the bytes a provider would have received.
  """

  use ExUnit.Case, async: true

  alias Pea.Compactor.{Budget, Summary}
  alias Pea.Content
  alias Pea.Error
  alias Pea.Session.Entry
  alias Pea.API.LoopbackServer
  alias Pea.Test.SSE
  alias Pea.Usage

  import Pea.Test.EntryFixtures

  doctest Pea.Compactor.Summary

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"

  # The alias the capture was recorded against, so a summarising call names the model
  # its replayed bytes came back from. `model/2` below addresses it to a loopback server.
  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")

  # The window the strategy is configured with, as the session would hand it over.
  @opts [context_window: 200_000]

  # The count either side of the mark, which is the window less the default
  # reserve of a fifth.
  @under 160_000
  @over 160_001

  test "is a compactor" do
    assert Pea.Compactor in (Summary.module_info(:attributes)[:behaviour] || [])
  end

  describe "should_compact?/3" do
    test "the window and the fixture stand where the constants say" do
      assert Budget.remaining(Budget.for_turn(empty(), @opts)) == 160_000
      assert Budget.for_turn(standing_at(@over), @opts).tokens == @over
    end

    test "is false while the history is under the mark" do
      refute Summary.should_compact?(standing_at(@under), @model, @opts)
    end

    test "is true once the history is over it" do
      assert Summary.should_compact?(standing_at(@over), @model, @opts)
    end

    test "is false for an empty history" do
      refute Summary.should_compact?(empty(), @model, @opts)
    end

    test "is true past a small window too" do
      assert Summary.should_compact?(standing_at(100_000), @model, context_window: 4_096)
    end

    test "is false with no window at all" do
      refute Summary.should_compact?(standing_at(100_000), @model, [])
    end
  end

  describe "context/1" do
    test "closes with the instruction, so the request is not a prefill" do
      context = Summary.context(exchanges(2))

      assert Enum.map(context.messages, & &1.role) == [
               :user,
               :assistant,
               :user,
               :assistant,
               :user
             ]

      assert List.last(context.messages) |> Pea.Message.text() == Summary.instruction()
    end

    test "carries the summariser's own system prompt and no tools" do
      context = Summary.context(exchanges(1))

      assert context.system == Summary.default_prompt()
      assert context.tools == []
    end

    # The entries are a fold's output, so folding them again would apply a
    # compaction among them a second time. What the summariser is shown is the
    # earlier summary as a message, which is the same thing the model saw.
    test "shows an earlier summary as the message it is rather than folding it again" do
      entries =
        with_seqs([compaction_entry(0, "they met")] ++ exchanges(1))

      texts = Summary.context(entries).messages |> Enum.map(&Pea.Message.text/1)

      assert "they met" in texts
    end
  end

  describe "text/2" do
    setup do
      {:ok, server} = LoopbackServer.start(body: File.read!(@haiku_fixture))

      %{server: server, slice: exchanges(2)}
    end

    test "returns what the model said and what saying it cost", %{server: server, slice: slice} do
      assert {:ok, summary, %Usage{} = usage} = Summary.text(slice, model(server))

      # The captured response is a haiku, not a summary — what is asserted is that the
      # text the model produced is what comes back, and that the call's cost comes with
      # it. Whether the prose is a good summary is a live-suite question.
      assert summary =~ "Falcon on the wire"
      assert Usage.total(usage) > 0
    end

    test "sends the slice under its own system prompt", %{server: server, slice: slice} do
      assert {:ok, _summary, _usage} = Summary.text(slice, model(server))

      body = request_body()

      assert body["system"] =~ "handoff summary"

      # And the entries being replaced are there to be summarised.
      assert Enum.any?(body["messages"], &(text_of(&1) =~ "ask 1"))
    end

    test "closes with a user turn asking for the summary", %{server: server, slice: slice} do
      assert {:ok, _summary, _usage} = Summary.text(slice, model(server))

      last = List.last(request_body()["messages"])

      assert last["role"] == "user"
      assert text_of(last) =~ "Summarise the conversation above"
    end

    test "sends the prompt it is given" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _summary, _usage} =
               Summary.text(exchanges(1), model(server), prompt: "Be terse.")

      assert request_body()["system"] == "Be terse."
    end

    test "sends the model's own options as given" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _summary, _usage} =
               Summary.text(exchanges(1), model(server, max_tokens: 900, temperature: 0.2))

      body = request_body()

      assert body["max_tokens"] == 900
      assert body["temperature"] == 0.2
    end

    test "is a :context_overflow error when the provider stops on the window" do
      {:ok, server} = LoopbackServer.start(body: SSE.stopped("model_context_window_exceeded"))

      assert {:error, %Error{type: :context_overflow}} =
               Summary.text(exchanges(1), model(server))
    end

    # A summary cut off at the cap is missing its later sections, so it is an error
    # rather than a summary.
    test "is an error when the call stops at the cap" do
      body = SSE.text_response("## Goal\nPort the", stop_reason: "max_tokens")
      {:ok, server} = LoopbackServer.start(body: body)

      assert {:error, %Error{type: :compactor} = error} =
               Summary.text(exchanges(1), model(server, max_tokens: 900))

      assert %{stop_reason: :max_tokens, max_tokens: 900} = error.detail
      assert error.message =~ "max_tokens"
    end

    # The session's tools and system prompt live on its context, and this call builds
    # its own, so neither has a way onto this wire.
    test "sends no tool declarations, whatever the session declared", %{server: server} do
      assert {:ok, _summary, _usage} = Summary.text(exchanges(1), model(server))

      body = request_body()

      refute Map.has_key?(body, "tools")
      assert body["system"] == Summary.default_prompt()
    end

    # The `:summarization` target rather than `:continuation`, which matters on the wire: a
    # replayed thinking signature certifies a turn that is not being replayed, and a
    # tool result whose call was flattened to text is a 400 as a `tool_result` block.
    test "renders the slice for summarising rather than for continuing", %{server: server} do
      entries = [
        user_entry(0, "ask 1"),
        assistant_entry(1,
          content: [Content.thinking("privately weighing it"), tool_call_content("call1")]
        ),
        tool_result_entry(2, "call1", "read", "file contents here")
      ]

      assert {:ok, _summary, _usage} = Summary.text(entries, model(server))

      raw = JSON.encode!(request_body())

      refute raw =~ "thinking"
      refute raw =~ "tool_use"
      refute raw =~ "tool_result"
      assert raw =~ "file contents here"
    end

    test "goes to the model it is handed", %{server: server, slice: slice} do
      model = %{model(server) | id: "other-alias"}

      assert {:ok, _summary, _usage} = Summary.text(slice, model)
      assert request_body()["model"] == "other-alias"
    end

    test "is empty when the model returned no text", %{slice: slice} do
      {:ok, server} = LoopbackServer.start(body: SSE.stopped("end_turn"))

      assert Summary.text(slice, model(server)) == {:ok, "", nil}
    end

    test "trims what came back padded", %{slice: slice} do
      body = SSE.text_response("\n they discussed it \n")
      {:ok, server} = LoopbackServer.start(body: body)

      assert Summary.text(slice, model(server)) == {:ok, "they discussed it", nil}
    end

    test "passes a wire failure through", %{slice: slice} do
      script =
        LoopbackServer.error(
          429,
          ~s({"error":{"type":"rate_limit_error","message":"slow down"}})
        )

      {:ok, server} = LoopbackServer.start(script: script)

      assert {:error, %Error{} = error} = Summary.text(slice, model(server))
      assert error.status == 429
    end
  end

  describe "compact/3" do
    test "returns the summary behind the preamble" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, message, nil} = Summary.compact(exchanges(3), model(server), [])
      assert message == Summary.preamble() <> "\n\nthey met"
    end

    test "carries what the summarising call cost" do
      {:ok, server} = LoopbackServer.start(body: File.read!(@haiku_fixture))

      assert {:ok, message, %Usage{} = usage} = Summary.compact(exchanges(3), model(server), [])

      assert Usage.total(usage) > 0
      assert message =~ Summary.preamble()
    end

    test "summarises every entry" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _message, _usage} = Summary.compact(exchanges(3), model(server), [])

      texts = Enum.map(request_body()["messages"], &text_of(&1))

      assert Enum.any?(texts, &(&1 =~ "ask 1"))
      assert Enum.any?(texts, &(&1 =~ "ask 3"))
    end

    test "summarises an earlier summary along with what came after it" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met again"))

      earlier =
        Entry.compaction(
          session_id: "s1",
          summary: "they met once",
          strategy: "summary"
        )

      assert {:ok, _message, _usage} =
               Summary.compact([earlier | exchanges(1)], model(server), [])

      texts = Enum.map(request_body()["messages"], &text_of(&1))

      assert Enum.any?(texts, &(&1 =~ "they met once"))
    end

    # No request reaches the server: there is nothing to describe.
    test "returns :noop for an empty history" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert Summary.compact([], model(server), []) == :noop
      refute_received {:loopback_request, _request}
    end

    test "returns :noop for a history that is only an earlier summary" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))
      earlier = Entry.compaction(session_id: "s1", summary: "s", strategy: "summary")

      assert Summary.compact([earlier], model(server), []) == :noop
      refute_received {:loopback_request, _request}
    end

    test "fails when the model said nothing" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("   "))

      assert {:error, %Error{type: :compactor, detail: %{model: _id}}} =
               Summary.compact(exchanges(3), model(server), [])
    end

    test "passes a wire failure through" do
      script = LoopbackServer.error(500, ~s({"error":{"type":"server_error","message":"boom"}}))
      {:ok, server} = LoopbackServer.start(script: script)

      assert {:error, %Error{}} = Summary.compact(exchanges(3), model(server), [])
    end

    # The strategy's own `:model` wins over the session's, and nothing is inherited
    # between the two: the override carries its own address.
    test "writes the summary with the strategy's own model when it names one" do
      {:ok, session} = LoopbackServer.start(body: SSE.text_response("they met"))
      {:ok, cheap} = LoopbackServer.start(body: SSE.text_response("they met, cheaply"))

      opts = [
        model: Pea.Model.new(Pea.API.LocalMessages, "cheap-alias", base_url: cheap.base_url)
      ]

      assert {:ok, message, _usage} = Summary.compact(exchanges(3), model(session), opts)

      assert message == Summary.preamble() <> "\n\nthey met, cheaply"
      assert request_body()["model"] == "cheap-alias"
    end

    test "spends its own cap rather than the session's" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _message, _usage} =
               Summary.compact(exchanges(1), model(server, max_tokens: 32_000), [])

      assert request_body()["max_tokens"] == 16_000
    end

    test "takes the cap from `:max_tokens`" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _message, _usage} =
               Summary.compact(exchanges(1), model(server), max_tokens: 4_000)

      assert request_body()["max_tokens"] == 4_000
    end

    test "sends `:prompt` as the system prompt" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      assert {:ok, _message, _usage} =
               Summary.compact(exchanges(1), model(server), prompt: "Be terse.")

      assert request_body()["system"] == "Be terse."
    end

    # Both spellings of it: `:thinking`, which every provider takes, and `:extra_body`,
    # where a caller can write the same field straight into the request. A filter
    # naming only the first would let the second through.
    test "does not think about it, whatever the session does" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      session =
        model(server,
          thinking: %{"type" => "enabled", "budget_tokens" => 1_024},
          extra_body: %{"thinking" => %{"type" => "enabled", "budget_tokens" => 1_024}}
        )

      assert {:ok, _message, _usage} = Summary.compact(exchanges(1), session, [])
      refute Map.has_key?(request_body(), "thinking")
    end

    # The rest of the session's inference parameters stay behind too, and this is what
    # makes the filter a take-list: nothing here had to name `:temperature` or
    # `:stop_sequences` for them to stay behind.
    test "leaves the session's inference parameters behind" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))
      session = model(server, temperature: 0.9, top_p: 0.5, stop_sequences: ["STOP"])

      assert {:ok, _message, _usage} = Summary.compact(exchanges(1), session, [])

      body = request_body()

      refute Map.has_key?(body, "temperature")
      refute Map.has_key?(body, "top_p")
      refute Map.has_key?(body, "stop_sequences")
    end

    # The strategy's own model is configured for this call, so its options go out,
    # with the cap set.
    test "keeps the strategy's own model's options, with the cap set" do
      {:ok, server} = LoopbackServer.start(body: SSE.text_response("they met"))

      summarizer =
        Pea.Model.new(Pea.API.LocalMessages, "cheap-alias",
          base_url: server.base_url,
          max_tokens: 500,
          extra_body: %{"output_config" => %{"effort" => "low"}}
        )

      assert {:ok, _message, _usage} =
               Summary.compact(exchanges(1), @model, model: summarizer, max_tokens: 8_000)

      body = request_body()

      assert body["max_tokens"] == 8_000
      assert body["output_config"] == %{"effort" => "low"}
    end

    test "retries once at twice the cap after a call stops at it" do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(SSE.text_response("## Goal", stop_reason: "max_tokens")),
            LoopbackServer.sse(SSE.text_response("they met"))
          ]
        )

      assert {:ok, message, _usage} =
               Summary.compact(exchanges(1), model(server), max_tokens: 1_000)

      assert message == Summary.preamble() <> "\n\nthey met"
      assert request_body()["max_tokens"] == 1_000
      assert request_body()["max_tokens"] == 2_000
    end

    test "fails when the retry stops at the cap too" do
      cut = LoopbackServer.sse(SSE.text_response("## Goal", stop_reason: "max_tokens"))
      {:ok, server} = LoopbackServer.start(scripts: [cut, cut])

      assert {:error, %Error{type: :compactor, detail: %{max_tokens: 2_000}}} =
               Summary.compact(exchanges(1), model(server), max_tokens: 1_000)
    end

    test "leaves out the oldest entries after the call overflows" do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(SSE.stopped("model_context_window_exceeded")),
            LoopbackServer.sse(SSE.text_response("they met"))
          ]
        )

      assert {:ok, _message, _usage} = Summary.compact(exchanges(5), model(server), [])

      first = Enum.map(request_body()["messages"], &text_of/1)
      second = Enum.map(request_body()["messages"], &text_of/1)

      assert Enum.any?(first, &(&1 =~ "ask 1"))

      # Seven of the ten entries, behind a note saying three went.
      assert Enum.any?(second, &(&1 =~ "[3 earlier entries were left out to fit the window]"))
      refute Enum.any?(second, &(&1 =~ "ask 1"))
      assert Enum.any?(second, &(&1 =~ "ask 5"))
    end

    test "keeps an earlier summary when it leaves entries out" do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(SSE.stopped("model_context_window_exceeded")),
            LoopbackServer.sse(SSE.text_response("they met"))
          ]
        )

      entries = with_seqs([compaction_entry(0, "they met once") | exchanges(5)])

      assert {:ok, _message, _usage} = Summary.compact(entries, model(server), [])

      _first = request_body()
      second = Enum.map(request_body()["messages"], &text_of/1)

      assert hd(second) == "they met once"
      refute Enum.any?(second, &(&1 =~ "ask 1"))
    end

    test "gives up after the shortest try overflows" do
      overflow = LoopbackServer.sse(SSE.stopped("model_context_window_exceeded"))
      {:ok, server} = LoopbackServer.start(scripts: List.duplicate(overflow, 4))

      assert {:error, %Error{type: :context_overflow}} =
               Summary.compact(exchanges(5), model(server), [])

      for _try <- 1..4, do: assert_receive({:loopback_request, _request})
      refute_received {:loopback_request, _fifth}
    end
  end

  defp tool_call_content(call_id), do: Content.tool_call(call_id, "read", %{})

  defp model(server, extra \\ []) do
    %{@model | opts: [base_url: server.base_url] ++ extra}
  end

  defp request do
    assert_receive {:loopback_request, request}

    request
  end

  defp request_body, do: request() |> Map.fetch!(:body) |> JSON.decode!()

  defp text_of(message), do: Enum.map_join(message["content"], &(&1["text"] || ""))
end
