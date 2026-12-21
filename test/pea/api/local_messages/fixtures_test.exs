defmodule Pea.API.LocalMessages.FixturesTest do
  use ExUnit.Case, async: true

  # Synthetic content follows llama-server b10330 framing, fragmentation,
  # usage fields and block ordering. Parse it independently of Pea.API.SSE.Decoder.

  @haiku "test/fixtures/llama_cpp_messages_haiku.sse"
  @tools "test/fixtures/llama_cpp_messages_haiku_tools.sse"
  @thinking "test/fixtures/llama_cpp_messages_haiku_thinking.sse"

  @all [@haiku, @tools, @thinking]

  defp read(path), do: File.read!(Path.expand(path, File.cwd!()))

  defp events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn block ->
      block
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        [field, value] = String.split(line, ": ", parts: 2)
        {field, value}
      end)
    end)
  end

  defp payloads(body), do: body |> events() |> Enum.map(&JSON.decode!(&1["data"]))

  defp by_type(body), do: body |> payloads() |> Map.new(&{&1["type"], &1})

  # The payloads of one delta type, in wire order. Most of what is interesting on this
  # wire is *where* an event sits relative to another one, so several tests below index
  # into the sequence rather than into a map.
  defp deltas(body, type) do
    for payload <- payloads(body), payload["delta"]["type"] == type, do: payload["delta"]
  end

  defp index_of(body, matcher) do
    body |> payloads() |> Enum.find_index(matcher)
  end

  # By wire index rather than through `by_type/1`, which is last-wins and therefore
  # answers with block 1 on every capture that has two.
  defp block_start(body, index) do
    Enum.find_value(payloads(body), fn payload ->
      payload["type"] == "content_block_start" && payload["index"] == index &&
        payload["content_block"]
    end)
  end

  describe "framing (the Messages API's, which is the premise)" do
    test "an event is a blank-line-terminated block of two `field: value` lines" do
      for path <- @all do
        for block <- String.split(read(path), "\n\n", trim: true) do
          lines = String.split(block, "\n", trim: true)

          assert length(lines) == 2, "#{path}: #{inspect(block)}"
          assert Enum.count(lines, &String.starts_with?(&1, "event: ")) == 1
          assert Enum.count(lines, &String.starts_with?(&1, "data: ")) == 1
        end
      end
    end

    test "the terminator is \\n\\n, not \\r\\n\\r\\n, on this wire too" do
      for path <- @all do
        assert read(path) =~ "\n\n"
        refute read(path) =~ "\r"
      end
    end

    test "the `event:` field and the payload's own `type` always agree" do
      # The translator treats the payload's `type` as authoritative. That is the same
      # choice as on the Anthropic path and it is only safe while they agree, so it is
      # re-asserted rather than assumed to transfer.
      for path <- @all, event <- events(read(path)) do
        assert event["event"] == JSON.decode!(event["data"])["type"]
      end
    end

    test "the body ends with its terminating blank line, so nothing is left to flush" do
      # Worth pinning because the flush path is exercised elsewhere by a deliberately
      # truncated body. If these captures ever end mid-event, the byte-at-a-time replay
      # in Pea.API.LocalMessagesTest starts depending on flush/1 by accident rather than
      # on purpose, and the flush test stops being the only thing that tests it.
      for path <- @all do
        assert String.ends_with?(read(path), "\n\n")
      end
    end

    test "no ping ever arrives" do
      # Two consequences, and the second is the reason this is a test. A slow local
      # generation has nothing keeping the socket warm — which is fine on loopback and
      # is why `receive_timeout` is not tightened for this provider. And a cloud
      # service's mid-stream ping is what proves the translator ignores an event type
      # it does not know: these bytes never exercise that path, so the tolerance is
      # pinned by a hand-built event in the translator's own tests and not here.
      for path <- @all do
        assert Enum.count(payloads(read(path)), &(&1["type"] == "ping")) == 0
      end
    end

    test "the JSON is compact, and that is not a discriminator" do
      # A cloud service may pad its payloads with a run of spaces before the closing
      # brace; llama.cpp does not. So two providers' `.sse` bytes can be visibly
      # different, which is a temptation `--decode` does not take: padding is a
      # serializer detail, one build change away from moving, and a framing that
      # guessed a provider from it would guess silently and be believed.
      for path <- @all do
        refute read(path) =~ ~r/\}[ \t]+\}/
      end
    end
  end

  describe "identity, which the wire is the wrong source for" do
    test "the message id is chatcmpl-prefixed, not msg_" do
      # Recorded as vindication rather than trivia: an `msg_`-shaped id discriminator
      # was one of the heuristics rejected for guessing a provider from bytes, and it would have mis-routed
      # the very first llama.cpp response.
      for path <- @all do
        id = by_type(read(path))["message_start"]["message"]["id"]

        assert id =~ ~r/^chatcmpl-[A-Za-z0-9]+$/
        refute id =~ ~r/^msg_/
      end
    end

    test "the `model` field is whatever --alias the server was started with" do
      # Not a model identity: the same weights answer under any alias, and an unknown
      # `model` in a *request* is served rather than rejected. Which is why the message
      # is attributed from the caller's %Pea.Model{} and this field is read by nothing.
      for path <- @all do
        assert by_type(read(path))["message_start"]["message"]["model"] == "pea-probe-2"
      end
    end

    test "nothing in the response identifies the request" do
      # The other half of `request_id/2` returning nil. There is no header (probed) and
      # there is no body field either — Anthropic's error bodies carry `request_id`,
      # and llama.cpp's carry nothing.
      for path <- @all do
        for payload <- payloads(read(path)) do
          refute Map.has_key?(payload, "request_id")
        end
      end
    end
  end

  describe "usage, which is the trap on this provider too — the opposite one" do
    test "counts are absolute, not cumulative" do
      # The exact inverse of Anthropic's hazard. There, output_tokens grows across the
      # two events and summing double-counts. Here message_start reports 0 and
      # message_delta reports the real total, so summing happens to be right and *this*
      # is what would break: a translator that special-cased Anthropic's cumulative
      # counts by subtracting the previous value would under-report on this wire.
      captured = by_type(read(@haiku))

      assert captured["message_start"]["message"]["usage"]["output_tokens"] == 0
      assert captured["message_delta"]["usage"]["output_tokens"] == 31
    end

    test "message_delta carries ONLY output_tokens, so a whole-object merge loses input" do
      # The single most valuable assertion in this file. `merge_usage/2` is a key-wise
      # Map.merge, and nothing in the Anthropic captures would notice if it were a
      # replace instead — there, message_delta repeats input_tokens and the cache
      # counts identically. Here it does not repeat them, so a replace reports
      # input: 0 on every llama.cpp request while still passing every Anthropic test.
      for path <- @all do
        delta_usage = by_type(read(path))["message_delta"]["usage"]

        assert Map.keys(delta_usage) == ["output_tokens"], "#{path}: #{inspect(delta_usage)}"
      end

      # And the value it would lose, which is not zero.
      assert by_type(read(@haiku))["message_start"]["message"]["usage"]["input_tokens"] == 23
    end

    test "there is no cache_creation_input_tokens key anywhere" do
      # Only cache *reads*. A local server has no cache to write to and does not
      # pretend otherwise, so `cache_write` is 0 because nothing reported it rather
      # than because a translator defaulted it.
      for path <- @all, payload <- payloads(read(path)) do
        usage = payload["usage"] || payload["message"]["usage"] || %{}

        refute Map.has_key?(usage, "cache_creation_input_tokens")
      end
    end

    test "cache reads ARE reported, and are larger than the fresh input on a second turn" do
      # Prompt caching on a server you run yourself, which is easy to assume is absent.
      # The tools capture was the second request against a warm slot: 5 fresh input
      # tokens against 153 read from cache.
      usage = by_type(read(@tools))["message_start"]["message"]["usage"]

      assert usage["cache_read_input_tokens"] == 153
      assert usage["input_tokens"] == 5
    end

    test "no reasoning token count, even on a capture that reasoned" do
      # 591 bytes of thinking and no number for it. So Pea.Usage.reasoning stays 0
      # here, and a budget that treated 0 as "did not think" would be wrong — it means
      # "not reported".
      for payload <- payloads(read(@thinking)) do
        usage = payload["usage"] || payload["message"]["usage"] || %{}

        refute Map.has_key?(usage, "reasoning_tokens")
        refute Map.has_key?(usage, "output_tokens_details")
      end
    end

    test "there is no total, so it has to be computed" do
      for path <- @all, payload <- payloads(read(path)) do
        usage = payload["usage"] || payload["message"]["usage"] || %{}

        refute Map.has_key?(usage, "total_tokens")
      end
    end
  end

  describe "content blocks interleave, which Anthropic's never do" do
    test "block 1 opens before block 0 stops" do
      # The divergence L.1 found and the one that could have been fatal. The
      # translator survives it because `open/4` keys `state.blocks` by the wire index
      # and assigns its own ordinal on first appearance — a property argued for on
      # other grounds, long before there was a wire that needed it.
      for path <- [@tools, @thinking] do
        opened_second =
          index_of(read(path), &(&1["type"] == "content_block_start" && &1["index"] == 1))

        stopped_first =
          index_of(read(path), &(&1["type"] == "content_block_stop" && &1["index"] == 0))

        assert opened_second < stopped_first, "#{path} did not interleave"
      end
    end

    test "block 0's signature arrives after block 1's deltas have started" do
      # The sharper version of the same thing: it is not merely that the stops are
      # late, it is that a *delta* for block 0 arrives after block 1 is streaming. A
      # translator holding one "current block" would attribute it to the wrong one.
      body = read(@thinking)

      first_delta_of_one =
        index_of(body, &(&1["type"] == "content_block_delta" && &1["index"] == 1))

      signature = index_of(body, &(&1["delta"]["type"] == "signature_delta"))

      assert first_delta_of_one < signature
    end

    test "the stops arrive together at the end, in ascending index order" do
      for path <- [@tools, @thinking] do
        stops =
          for payload <- payloads(read(path)),
              payload["type"] == "content_block_stop",
              do: payload["index"]

        assert stops == [0, 1]
      end
    end
  end

  describe "thinking, which neither cloud capture has" do
    test "a thinking block's start carries `thinking`, not `text`" do
      assert block_start(read(@thinking), 0) == %{"type" => "thinking", "thinking" => ""}
    end

    test "exactly one signature_delta arrives, carrying the empty string" do
      # Not absent, which is what the plan guessed before probing. So the new case is
      # `signature: ""` rather than `signature: nil`, and `put_unless_nil` therefore
      # sends `"signature": ""` back on a replay — probed as a 200, both that way and
      # with the key omitted, so nothing needs fixing up in either direction.
      for path <- [@tools, @thinking] do
        assert deltas(read(path), "signature_delta") == [
                 %{"type" => "signature_delta", "signature" => ""}
               ]
      end
    end

    test "the thinking text arrives as many deltas and is not empty" do
      fragments = for delta <- deltas(read(@thinking), "thinking_delta"), do: delta["thinking"]

      assert length(fragments) > 100
      assert IO.iodata_to_binary(fragments) =~ ~r/\S/
    end

    test "a reasoning turn still stops with end_turn, not a new stop reason" do
      # `@stop_reasons` needed nothing, and this is the assertion that says so from the
      # bytes rather than from the probe notes.
      assert by_type(read(@thinking))["message_delta"]["delta"]["stop_reason"] == "end_turn"
    end
  end

  describe "the tool-use capture" do
    test "a tool block's content_block_start carries an id and a name" do
      # The finding that made the shared translator possible: there is an id, so there
      # is nothing to synthesise. 32 characters of alphanumerics with no `toolu_`
      # prefix — a different shape from Anthropic's, and Pea reads neither shape.
      block = block_start(read(@tools), 1)

      assert block["type"] == "tool_use"
      assert block["name"] == "get_weather"
      assert block["id"] == "ExampleToolCall00000000000000000"
      refute block["id"] =~ ~r/^toolu_/
    end

    test "the id matches the charset the Anthropic API validates ids against" do
      # Which is what makes the round trip work: this id goes back to *this* server in
      # a tool_result as is.
      id = block_start(read(@tools), 1)["id"]

      assert id =~ ~r/^[a-zA-Z0-9_-]+$/
      assert String.length(id) == 32
    end

    test "the tool block carries no `input` key at all, where Anthropic sends an empty map" do
      # A closed-key-set validator would reject one of the two. Neither field is read —
      # the arguments come from the deltas — which is why both are fine.
      block = block_start(read(@tools), 1)

      refute Map.has_key?(block, "input")
      refute Map.has_key?(block, "caller")
    end

    test "arguments arrive as eight fragments, the first of which is `{` and not empty" do
      # Anthropic's first fragment is the empty string, which the translator drops so
      # subscribers never see a meaningless delta. llama.cpp's first fragment is real
      # content, so a translator that skipped the first fragment rather than skipping
      # *empty* ones would silently corrupt every tool call here into invalid JSON.
      fragments = for delta <- deltas(read(@tools), "input_json_delta"), do: delta["partial_json"]

      assert fragments == ["{", "\"", "city", "\":", " \"", "Mel", "bourne", "\"}"]
      refute "" in fragments
    end

    test "the fragments are only valid concatenated" do
      fragments = for delta <- deltas(read(@tools), "input_json_delta"), do: delta["partial_json"]

      assert Enum.any?(fragments, &match?({:error, _}, JSON.decode(&1)))
      assert JSON.decode!(Enum.join(fragments)) == %{"city" => "Melbourne"}
    end

    test "a tool-use turn stops with tool_use, and reasons first" do
      # The tool call is at wire index 1 because the model thought before calling it —
      # with `--reasoning on` that is the normal shape, not an edge case, so the tool
      # capture is also an interleaving capture.
      body = read(@tools)

      assert by_type(body)["message_delta"]["delta"]["stop_reason"] == "tool_use"

      starts =
        for payload <- payloads(body),
            payload["type"] == "content_block_start",
            do: {payload["index"], payload["content_block"]["type"]}

      assert starts == [{0, "thinking"}, {1, "tool_use"}]
    end
  end

  describe "message_start and message_delta carry fields Anthropic's do not" do
    test "message_start's message is a whole empty message, with nils" do
      # `content: []`, `stop_reason: nil`, `stop_sequence: nil`. Harmless, and worth
      # pinning: a translator reading `stop_reason` off message_start would take nil
      # for "no stop reason yet" here and be right, but only by luck.
      message = by_type(read(@haiku))["message_start"]["message"]

      assert message["content"] == []
      assert message["role"] == "assistant"
      assert message["type"] == "message"
      assert message["stop_reason"] == nil
      assert message["stop_sequence"] == nil
    end

    test "the stop reason arrives in message_delta, and message_stop carries nothing" do
      captured = by_type(read(@haiku))

      assert captured["message_delta"]["delta"] == %{
               "stop_reason" => "end_turn",
               "stop_sequence" => nil
             }

      assert captured["message_stop"] == %{"type" => "message_stop"}
    end
  end

  describe "the error capture" do
    test "a bad api key is an authentication_error, and `code` is a NUMBER" do
      # The one field a reader coming from Anthropic would guess wrong, and the reason
      # LocalMessages.Errors is its own module rather than an alias.
      body = read("test/fixtures/llama_cpp_error_401_invalid_key.json") |> JSON.decode!()

      assert body["error"]["message"] == "Invalid API Key"
      assert body["error"]["type"] == "authentication_error"
      assert body["error"]["code"] == 401
      assert is_integer(body["error"]["code"])
    end

    test "there is no `type: error` envelope and no request_id, unlike Anthropic's" do
      # Anthropic's error body is `{"type":"error","error":{...},"request_id":"req_..."}`.
      # llama.cpp's is the bare `error` object. So `http_error/3` reads `body["error"]`
      # and nothing else, and there is no second source for a request id.
      body = read("test/fixtures/llama_cpp_error_401_invalid_key.json") |> JSON.decode!()

      assert Map.keys(body) == ["error"]
      refute Map.has_key?(body, "request_id")
    end

    test "an error body is plain JSON, so the error path must not run the SSE decoder" do
      body = read("test/fixtures/llama_cpp_error_401_invalid_key.json")

      assert {:ok, %{"error" => _}} = JSON.decode(body)
      refute body =~ "\n\n"
    end
  end
end
