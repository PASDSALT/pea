defmodule Pea.Test.SSE do
  @moduledoc """
  Builds Messages-wire SSE bodies for tests, event by event.

  The suites that drive `Pea.API.Request`, `Pea.Runtime.Server` and the compactors
  through `Pea.API.LoopbackServer` need responses a capture cannot provide: a
  stream that stops with a particular reason, a tool call with arguments the test
  chose, an error event injected after a 200. Each function here composes the
  handful of events one of those answers is, so a test names the answer rather than
  the frame sequence.

  Everything returns a binary, already framed as `event: <type>\\ndata: <json>\\n\\n`,
  because that is what `Pea.API.SSE.Decoder` reads and what `LoopbackServer.sse/2`
  serves. A test that wants to cut a body at an arbitrary offset or serve it in
  chunks concatenates these and hands the result to the server.

  ## Usage is absent unless asked for

  None of the whole-response builders carries `usage` unless given `:usage`, so the
  translator reports `nil` — which `c:Pea.Compactor.compact/3` allows, and which
  is what a usage-free reply is pinned against. `message_start`'s usage and
  `message_delta`'s usage are the same `:usage` map; a test that cares about the
  split builds the events itself with `event/1`.
  """

  @headers [{"content-type", "text/event-stream"}]

  @doc """
  Returns the response headers a Messages endpoint answers a 200 with.

  For a hand-written `LoopbackServer` script: `{:status, 200, Pea.Test.SSE.headers()}`.
  """
  @spec headers() :: [{String.t(), String.t()}]
  def headers, do: @headers

  @doc """
  Frames one event: the payload's `"type"` becomes the `event:` line, the payload the `data:`.

  ## Examples

      iex> Pea.Test.SSE.event(%{"type" => "ping"})
      "event: ping\\ndata: {\\"type\\":\\"ping\\"}\\n\\n"
  """
  @spec event(map()) :: binary()
  def event(%{"type" => type} = payload) do
    "event: #{type}\ndata: #{JSON.encode!(payload)}\n\n"
  end

  @doc """
  Frames a list of events in order.
  """
  @spec events([map()]) :: binary()
  def events(payloads), do: Enum.map_join(payloads, &event/1)

  @doc """
  Returns the two events that open a text answer: `message_start` and a text block at index 0.

  A list of payload maps rather than a framed binary, so a test can append deltas and
  frame the lot with `events/1`, or cut the body between events.

  ## Options

    * `:id` — the message id. Defaults to `"chatcmpl-abc"`.
    * `:usage` — a usage map for `message_start`. Absent by default.

  ## Examples

      iex> [start, block] = Pea.Test.SSE.opening(usage: %{"input_tokens" => 11})
      iex> {start["message"]["usage"], block["content_block"]}
      {%{"input_tokens" => 11}, %{"type" => "text", "text" => ""}}
  """
  @spec opening(keyword()) :: [map()]
  def opening(opts \\ []) do
    message = %{"id" => Keyword.get(opts, :id, "chatcmpl-abc"), "role" => "assistant"}

    message =
      case Keyword.fetch(opts, :usage) do
        {:ok, usage} -> Map.put(message, "usage", usage)
        :error -> message
      end

    [
      %{"type" => "message_start", "message" => message},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      }
    ]
  end

  @doc """
  Returns a `content_block_delta` carrying `text` for the block at `index`.
  """
  @spec text_delta(String.t(), non_neg_integer()) :: map()
  def text_delta(text, index \\ 0) do
    %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "text_delta", "text" => text}
    }
  end

  @doc """
  Returns the events that close a message: `content_block_stop`, `message_delta`, `message_stop`.

  ## Options

    * `:stop_reason` — defaults to `"end_turn"`.
    * `:usage` — a usage map for `message_delta`. Absent by default.
    * `:index` — the block to stop. Defaults to 0; `nil` stops no block.
  """
  @spec closing(keyword()) :: [map()]
  def closing(opts \\ []) do
    delta = %{
      "type" => "message_delta",
      "delta" => %{"stop_reason" => Keyword.get(opts, :stop_reason, "end_turn")}
    }

    delta =
      case Keyword.fetch(opts, :usage) do
        {:ok, usage} -> Map.put(delta, "usage", usage)
        :error -> delta
      end

    stop =
      case Keyword.get(opts, :index, 0) do
        nil -> []
        index -> [%{"type" => "content_block_stop", "index" => index}]
      end

    stop ++ [delta, %{"type" => "message_stop"}]
  end

  @doc """
  Builds a whole 200 whose only content block is `text`.

  What a session driving a turn and a compactor summarising a slice both need: "the
  model said this and stopped". Takes `opening/1`'s and `closing/1`'s options.

  ## Examples

      iex> body = Pea.Test.SSE.text_response("hello")
      iex> {:ok, events, _} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), body)
      iex> Enum.map(events, & &1.type)
      ["message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop"]
  """
  @spec text_response(String.t(), keyword()) :: binary()
  def text_response(text, opts \\ []) do
    events(opening(opts) ++ [text_delta(text)] ++ closing(Keyword.delete(opts, :usage)))
  end

  @doc """
  Builds a 200 that opens a message and stops it with `reason`, saying nothing.

  The shape of every generation that produced no output: `"end_turn"` for a model
  that had nothing to say, `"model_context_window_exceeded"` for a history the
  service refused.

  ## Examples

      iex> body = Pea.Test.SSE.stopped("model_context_window_exceeded")
      iex> {:ok, [_start, delta, _stop], _} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), body)
      iex> JSON.decode!(delta.data)["delta"]
      %{"stop_reason" => "model_context_window_exceeded"}
  """
  @spec stopped(String.t(), keyword()) :: binary()
  def stopped(reason, opts \\ []) do
    [start | _block] = opening(opts)
    events([start | closing(stop_reason: reason, index: nil)])
  end

  @doc """
  Builds a 200 in which the model calls one tool and stops with `tool_use`.

  The arguments travel as a single `input_json_delta`, which is how a whole small
  argument map usually arrives; a test that wants them fragmented builds the deltas
  itself.

  ## Options

    * `:id` — the message id, as `opening/1`.
    * `:usage` — a usage map for `message_delta`.

  ## Examples

      iex> body = Pea.Test.SSE.tool_call("toolu_1", "bash", %{"command" => "ls"})
      iex> {:ok, events, _} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), body)
      iex> Enum.map(events, & &1.type)
      ["message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop"]
  """
  @spec tool_call(String.t(), String.t(), map(), keyword()) :: binary()
  def tool_call(id, name, arguments, opts \\ []) do
    tool_calls([{id, name, arguments}], opts)
  end

  @doc """
  Builds a 200 in which the model calls several tools in one message and stops with
  `tool_use`.

  Each call is `{id, name, arguments}`, one content block each, in order.

  ## Examples

      iex> body = Pea.Test.SSE.tool_calls([{"toolu_1", "read", %{}}, {"toolu_2", "bash", %{}}])
      iex> {:ok, events, _} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), body)
      iex> Enum.count(events, &(&1.type == "content_block_start"))
      2
  """
  @spec tool_calls([{String.t(), String.t(), map()}], keyword()) :: binary()
  def tool_calls(calls, opts \\ []) when is_list(calls) do
    [start | _block] = opening(opts)
    last = length(calls) - 1

    blocks =
      calls
      |> Enum.with_index()
      |> Enum.flat_map(fn {{id, name, arguments}, index} ->
        [
          %{
            "type" => "content_block_start",
            "index" => index,
            "content_block" => %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{}}
          },
          %{
            "type" => "content_block_delta",
            "index" => index,
            "delta" => %{"type" => "input_json_delta", "partial_json" => JSON.encode!(arguments)}
          }
        ] ++ if index < last, do: [%{"type" => "content_block_stop", "index" => index}], else: []
      end)

    closing =
      closing(Keyword.merge(Keyword.take(opts, [:usage]), stop_reason: "tool_use", index: last))

    events([start | blocks] ++ closing)
  end

  @doc """
  Frames an `error` event — the mid-stream failure a Messages endpoint can send after a 200.

  `type` is looked up in the provider's `Pea.API.Errors` module, so a test pins a
  code by naming one that module lists, such as `"server_error"` for llama.cpp.

  ## Examples

      iex> frame = Pea.Test.SSE.error_event("server_error", "boom")
      iex> {:ok, [event], _} = Pea.API.SSE.Decoder.decode(Pea.API.SSE.Decoder.new(), frame)
      iex> {event.type, JSON.decode!(event.data)["error"]["message"]}
      {"error", "boom"}
  """
  @spec error_event(String.t(), String.t()) :: binary()
  def error_event(type, message) do
    event(%{"type" => "error", "error" => %{"type" => type, "message" => message}})
  end
end
