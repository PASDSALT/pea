defmodule Pea.API.Messages.BodyTest do
  @moduledoc """
  The body builder, asserted on as structure rather than bytes.

  Organised to mirror `Pea.API.Bedrock.ConverseStreamTest`, so the two can be read side
  by side — which is how a divergence between the schemas gets noticed rather than
  copy-pasted.

  Built against an Anthropic model, because every constraint asserted here was probed
  against the live Anthropic API and Anthropic is the service that enforces them.
  llama.cpp sends the same bytes and validates none of them, so the local servers'
  claims are asserted here too, under "keeps to the protocol".
  """

  use ExUnit.Case, async: true

  import Pea.Test.EntryFixtures, only: [user_entry: 2, assistant_entry: 2]

  alias Pea.{Content, Message, Model, Session}
  alias Pea.Session.Entry
  alias Pea.API.{Context, ToolDecl}
  alias Pea.API.Messages.Body

  doctest Pea.API.Messages.Body

  setup do
    %{model: Model.new(Pea.API.Anthropic, "claude-haiku-4-5")}
  end

  # `:system` and `:tools` are the context's; everything else is a call option, which
  # lives on the model.
  defp body(messages, model, opts \\ []) do
    {context_opts, model_opts} = Keyword.split(opts, [:system, :tools])

    Context.new([messages: messages] ++ context_opts)
    |> Body.build_body(%{model | opts: model.opts ++ model_opts})
  end

  describe "build_body/2 messages" do
    test "tags every content block with its type", %{model: model} do
      # The structural difference from Bedrock, where a block is a single-key map and
      # the key *is* the type.
      assert %{"messages" => messages} = body([Message.user("hi")], model)

      assert messages == [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]}
             ]
    end

    test "keeps several blocks in one message in order", %{model: model} do
      message = Message.user([Content.text("first"), Content.text("second")])

      assert %{"messages" => [%{"content" => blocks}]} = body([message], model)
      assert Enum.map(blocks, & &1["text"]) == ["first", "second"]
    end

    test "carries assistant messages with their role", %{model: model} do
      messages = [Message.user("hi"), Message.assistant([Content.text("hello")], [])]

      assert %{"messages" => [%{"role" => "user"}, %{"role" => "assistant"} = assistant]} =
               body(messages, model)

      assert assistant["content"] == [%{"type" => "text", "text" => "hello"}]
    end

    test "always says stream", %{model: model} do
      # Pea has no non-streaming path, and without this the API answers with a single
      # JSON document the SSE decoder sees as zero events — a stream that succeeds and
      # produces nothing.
      assert %{"stream" => true} = body([Message.user("hi")], model)
    end

    test "puts the model id in the body", %{model: model} do
      assert %{"model" => id} = body([Message.user("hi")], model)
      assert id == model.id
    end
  end

  describe "build_body/2 empty text" do
    test "replaces an empty text block with a placeholder", %{model: model} do
      # Anthropic rejects `text content blocks must be non-empty`. The placeholder is
      # visible in a captured body, which a silently dropped block would not be.
      assert %{"messages" => [%{"content" => blocks}]} =
               body([Message.user([Content.text("")])], model)

      assert blocks == [%{"type" => "text", "text" => "<empty>"}]
    end

    test "replaces a message with no content blocks at all", %{model: model} do
      assert %{"messages" => [%{"content" => blocks}]} = body([Message.user([])], model)
      assert blocks == [%{"type" => "text", "text" => "<empty>"}]
    end

    test "leaves whitespace-only text alone", %{model: model} do
      # Only "" is rejected. Trimming would be Pea deciding a caller's whitespace was
      # a mistake.
      assert %{"messages" => [%{"content" => [block]}]} =
               body([Message.user([Content.text("  ")])], model)

      assert block["text"] == "  "
    end
  end

  describe "build_body/2 tool calls and results" do
    test "encodes a tool call as tool_use with its input", %{model: model} do
      call = Content.tool_call("toolu_1", "get_weather", %{"city" => "Melbourne"})
      messages = [Message.user("weather?"), Message.assistant([call], [])]

      assert %{"messages" => [_user, %{"content" => [block]}]} = body(messages, model)

      assert block == %{
               "type" => "tool_use",
               "id" => "toolu_1",
               "name" => "get_weather",
               "input" => %{"city" => "Melbourne"}
             }
    end

    test "encodes a tool result as a tool_result block in a user message", %{model: model} do
      messages = [Message.tool_result("toolu_1", "get_weather", "18C")]

      assert %{"messages" => [message]} = body(messages, model)
      assert message["role"] == "user"

      assert message["content"] == [
               %{
                 "type" => "tool_result",
                 "tool_use_id" => "toolu_1",
                 "content" => [%{"type" => "text", "text" => "18C"}]
               }
             ]
    end

    test "omits is_error rather than sending false", %{model: model} do
      messages = [Message.tool_result("toolu_1", "read", "contents")]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      refute Map.has_key?(block, "is_error")
    end

    test "sends is_error true when the tool failed", %{model: model} do
      messages = [Message.tool_result("toolu_1", "read", "ENOENT", error?: true)]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block["is_error"] == true
    end

    test "collapses consecutive tool results into one user message", %{model: model} do
      # Tidiness rather than a requirement: probed live, two tool_uses answered by
      # two separate consecutive user messages are accepted, as is a tool_result
      # sharing its message with a text block. Kept because it produces the shape the
      # API documents.
      messages = [
        Message.tool_result("toolu_1", "read", "a"),
        Message.tool_result("toolu_2", "read", "b")
      ]

      assert %{"messages" => [message]} = body(messages, model)
      assert length(message["content"]) == 2
      assert Enum.map(message["content"], & &1["tool_use_id"]) == ["toolu_1", "toolu_2"]
    end

    test "does not collapse tool results separated by another message", %{model: model} do
      messages = [
        Message.tool_result("toolu_1", "read", "a"),
        Message.user("and then?"),
        Message.tool_result("toolu_2", "read", "b")
      ]

      assert %{"messages" => messages} = body(messages, model)
      assert length(messages) == 3
    end

    test "sends a call's id and its result's tool_use_id as given", %{model: model} do
      messages = [
        Message.user("read it"),
        Message.assistant([Content.tool_call("call:1/read", "read", %{})], []),
        Message.tool_result("call:1/read", "read", "contents")
      ]

      assert %{"messages" => [_user, assistant, result]} = body(messages, model)

      assert [%{"id" => "call:1/read"}] = assistant["content"]
      assert [%{"tool_use_id" => "call:1/read"}] = result["content"]
    end

    test "does not truncate a long id, unlike Bedrock's 64-byte cap", %{model: model} do
      # Ids of 65, 100, 256 and 1024 bytes were all accepted live. Truncating would
      # be the one way to turn a valid history into an orphaned tool call: two
      # distinct ids sharing a 64-byte prefix would collapse into one.
      long = String.duplicate("a", 100)
      messages = [Message.tool_result(long, "read", "contents")]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block["tool_use_id"] == long
    end

    for error? <- [false, true] do
      test "preserves an empty tool result through the session pipeline with error? #{error?}", %{
        model: model
      } do
        entries = [
          user_entry(0, "read it"),
          assistant_entry(1,
            content: [Content.tool_call("toolu_1", "read", %{})],
            stop_reason: :tool_use
          ),
          Entry.tool_result(
            session_id: "s1",
            seq: 2,
            tool_call_id: "toolu_1",
            name: "read",
            content: [],
            error?: unquote(error?)
          )
        ]

        assert %{"messages" => [_user, assistant, result]} =
                 entries
                 |> Session.context()
                 |> Session.to_api_context(:continuation)
                 |> Body.build_body(model)

        assert [%{"type" => "tool_use", "id" => "toolu_1"}] = assistant["content"]
        assert result["role"] == "user"

        expected = %{
          "type" => "tool_result",
          "tool_use_id" => "toolu_1",
          "content" => [%{"type" => "text", "text" => "<empty>"}]
        }

        expected = if unquote(error?), do: Map.put(expected, "is_error", true), else: expected
        assert result["content"] == [expected]
      end
    end

    test "a tool result with an empty body gets the text placeholder", %{model: model} do
      messages = [Message.tool_result("toolu_1", "read", "")]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block["content"] == [%{"type" => "text", "text" => "<empty>"}]
    end
  end

  describe "build_body/2 thinking" do
    test "sends a thinking block with its signature", %{model: model} do
      thinking = Content.thinking("step by step", signature: "sig-abc")
      messages = [Message.assistant([thinking, Content.text("done")], [])]

      assert %{"messages" => [%{"content" => [block, _text]}]} = body(messages, model)

      assert block == %{
               "type" => "thinking",
               "thinking" => "step by step",
               "signature" => "sig-abc"
             }
    end

    test "sends a thinking block without a signature rather than dropping it", %{model: model} do
      # The API rejects this, loudly, which is the intent: a silently dropped thinking
      # block changes what the model believes it already reasoned about.
      messages = [Message.assistant([Content.thinking("unsigned")], [])]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block == %{"type" => "thinking", "thinking" => "unsigned"}
    end

    test "sends a redacted thinking block's data unchanged", %{model: model} do
      data = Base.encode64(<<0, 1, 2, 255>>)
      redacted = Content.thinking(data, redacted?: true)
      messages = [Message.assistant([redacted], [])]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block == %{"type" => "redacted_thinking", "data" => data}
    end

    test "passes a thinking config through when asked", %{model: model} do
      assert %{"thinking" => %{"type" => "adaptive"}} =
               body([Message.user("hi")], model, thinking: %{"type" => "adaptive"})
    end

    test "omits the thinking config entirely when not asked", %{model: model} do
      # Opt-in, because extended thinking changes the shape of the response.
      refute Map.has_key?(body([Message.user("hi")], model), "thinking")
    end
  end

  describe "build_body/2 images" do
    test "takes the MIME type directly as media_type", %{model: model} do
      # Unlike Bedrock's four-value format enum, so there is nothing to look up and
      # nothing to raise on for an unexpected type.
      image = Content.image(<<137, 80, 78, 71>>, "image/png")
      messages = [Message.user([image])]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)

      assert block == %{
               "type" => "image",
               "source" => %{
                 "type" => "base64",
                 "media_type" => "image/png",
                 "data" => Base.encode64(<<137, 80, 78, 71>>)
               }
             }
    end

    test "does not raise on a MIME type Bedrock has no format for", %{model: model} do
      messages = [Message.user([Content.image(<<0>>, "image/avif")])]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block["source"]["media_type"] == "image/avif"
    end
  end

  describe "build_body/2 system and tools" do
    test "sends the system prompt as a bare top-level string", %{model: model} do
      # Anthropic has no system message role; passing one is a 400. Pea.API.Context holds
      # the prompt separately, which turns out to have been the portable decision.
      assert %{"system" => "Be terse."} =
               body([Message.user("hi")], model, system: "Be terse.")
    end

    test "omits system entirely when there is none", %{model: model} do
      refute Map.has_key?(body([Message.user("hi")], model), "system")
    end

    test "omits system when it is an empty string", %{model: model} do
      refute Map.has_key?(body([Message.user("hi")], model, system: ""), "system")
    end

    test "sends tools unwrapped, with input_schema", %{model: model} do
      tool =
        ToolDecl.new("get_weather", "Weather by city", %{
          "type" => "object",
          "properties" => %{"city" => %{"type" => "string"}}
        })

      assert %{"tools" => [spec]} = body([Message.user("hi")], model, tools: [tool])

      # No toolSpec wrapper, unlike Bedrock, and the schema key is input_schema.
      assert spec == %{
               "name" => "get_weather",
               "description" => "Weather by city",
               "input_schema" => %{
                 "type" => "object",
                 "properties" => %{"city" => %{"type" => "string"}}
               }
             }
    end

    test "never sends an output schema", %{model: model} do
      tool =
        ToolDecl.new("count", "Count lines", %{"type" => "object"},
          output_schema: %{"type" => "object"}
        )

      assert %{"tools" => [spec]} = body([Message.user("hi")], model, tools: [tool])
      assert Map.keys(spec) == ["description", "input_schema", "name"]
    end

    test "omits tools entirely when there are none", %{model: model} do
      # An empty list is a 400. Omitting is the difference between "no tools" and
      # "tools, but zero of them".
      refute Map.has_key?(body([Message.user("hi")], model, tools: []), "tools")
    end
  end

  describe "build_body/2 inference parameters" do
    test "puts them at the top level, not under a config object", %{model: model} do
      assert result =
               body([Message.user("hi")], model,
                 max_tokens: 100,
                 temperature: 0.2,
                 top_p: 0.8,
                 stop_sequences: ["STOP"]
               )

      assert result["max_tokens"] == 100
      assert result["temperature"] == 0.2
      assert result["top_p"] == 0.8
      assert result["stop_sequences"] == ["STOP"]

      # Bedrock's inferenceConfig has no counterpart here.
      refute Map.has_key?(result, "inferenceConfig")
    end

    test "always writes max_tokens, because it is required", %{model: model} do
      assert %{"max_tokens" => 4096} = body([Message.user("hi")], model)
    end

    test "passes a large max_tokens through rather than clamping it", %{model: model} do
      # Anthropic names its real ceiling in the 400. Pea holds no ceiling to clamp
      # against, so the ask goes out as written and the service is the one that says
      # no — an error naming the limit beats a body that silently asked for less.
      assert %{"max_tokens" => 999_999} =
               body([Message.user("hi")], model, max_tokens: 999_999)
    end

    test "omits the optional parameters when not given", %{model: model} do
      result = body([Message.user("hi")], model)

      for key <- ["temperature", "top_p", "stop_sequences"] do
        refute Map.has_key?(result, key), "#{key} should be omitted, not defaulted"
      end
    end
  end

  describe "build_body/2 :extra_body" do
    test "merges arbitrary keys in", %{model: model} do
      assert %{"metadata" => %{"user_id" => "u1"}} =
               body([Message.user("hi")], model,
                 extra_body: %{"metadata" => %{"user_id" => "u1"}}
               )
    end

    test "is merged last, so it can override anything above it", %{model: model} do
      # The escape hatch for beta features Pea does not model. Last-wins is what
      # makes it an escape hatch rather than a suggestion.
      assert %{"max_tokens" => 7} =
               body([Message.user("hi")], model,
                 max_tokens: 100,
                 extra_body: %{"max_tokens" => 7}
               )
    end
  end

  describe "build_body/2 encodes to JSON" do
    test "the whole body round-trips through JSON unchanged", %{model: model} do
      tool = ToolDecl.new("read", "Read a file", %{"type" => "object"})

      messages = [
        Message.user([Content.text("read it"), Content.image(<<1, 2>>, "image/jpeg")]),
        Message.assistant(
          [Content.thinking("hm", signature: "s"), Content.tool_call("t1", "read")],
          []
        ),
        Message.tool_result("t1", "read", "contents")
      ]

      built = body(messages, model, system: "Be terse.", tools: [tool], max_tokens: 64)

      assert {:ok, decoded} = built |> JSON.encode!() |> JSON.decode()

      # Everything the builder produces has to survive encoding: a struct or an atom
      # key that slipped in would raise here rather than at request time.
      assert decoded == built
    end

    test "a model no service knows still builds", %{model: _model} do
      # The builder reads the id and the opts off the model and asks no service about
      # either, which is what lets a hand-built Model reach the wire for an unknown-id
      # test.
      model = %Model{id: "claude-does-not-exist", provider: Pea.API.Anthropic}

      assert %{"model" => "claude-does-not-exist", "max_tokens" => 4096} =
               body([Message.user("hi")], model)
    end
  end

  # The local servers validate nothing, so the body they get has no live oracle. What
  # keeps a capture from one server readable as evidence about another is that the
  # same bytes go to both. Asserted against a local model, because these are the
  # claims that would break first if a local knob leaked into the shared body.
  describe "build_body/2 keeps to the protocol" do
    setup do
      %{model: Model.new(Pea.API.LocalMessages, "pea-probe-2")}
    end

    test "invents nothing server-shaped on a plain request", %{model: model} do
      # llama-server's own API has `cache_prompt`, `n_predict`, `chat_template_kwargs`
      # and a dozen more. Asserted as the whole key set, so a field added here has to
      # be added to a test on purpose.
      built = body([Message.user("hi")], model)

      assert Enum.sort(Map.keys(built)) == ["max_tokens", "messages", "model", "stream"]
      assert built["stream"] == true
    end

    test "a bare sampling option is ignored, not forwarded", %{model: model} do
      # `top_k` is not part of the Messages protocol. Forwarding it would be a 400 on
      # Anthropic for a request that is valid locally. `:extra_body` is the way in.
      built = body([Message.user("hi")], model, top_k: 20, min_p: 0.05)

      refute Map.has_key?(built, "top_k")
      refute Map.has_key?(built, "min_p")
    end

    test "a thinking block replays with the empty signature a local server sent", %{model: model} do
      # Every `signature_delta` in the llama.cpp captures is `""`. `""` is not `nil`
      # and must not be treated as absent: a thinking block sent without a signature
      # is a 400 on Anthropic.
      messages = [Message.assistant([Content.thinking("some reasoning", signature: "")], [])]

      assert %{"messages" => [%{"content" => [block]}]} = body(messages, model)
      assert block == %{"type" => "thinking", "thinking" => "some reasoning", "signature" => ""}
    end

    test "a captured llama.cpp tool-call id survives normalisation byte-identically", %{
      model: model
    } do
      # Thirty-two bytes of `[A-Za-z0-9]` with no `toolu_` prefix, from
      # test/fixtures/llama_cpp_messages_haiku_tools.sse. Both halves of the round trip
      # come back unchanged and still point at each other.
      id = "ExampleToolCall00000000000000000"

      messages = [
        Message.assistant([Content.tool_call(id, "get_weather", %{"city" => "Melbourne"})], []),
        Message.tool_result(id, "get_weather", ~s({"temp_c": 14}))
      ]

      assert %{"messages" => [assistant, user]} = body(messages, model)
      assert [%{"type" => "tool_use", "id" => ^id}] = assistant["content"]
      assert [%{"type" => "tool_result", "tool_use_id" => ^id}] = user["content"]
    end
  end
end
