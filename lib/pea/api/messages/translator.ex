defmodule Pea.API.Messages.Translator do
  @moduledoc """
  Implements the `Pea.API.Translator` behaviour for Messages providers.

      translator = Pea.API.Messages.Translator.new(model, errors: Pea.API.LocalMessages.Errors)
      {:ok, events, translator} = Pea.API.Messages.Translator.translate(translator, sse_events)
      {:message_end, stop_reason, message} = Pea.API.Messages.Translator.finish(translator, nil)
  """

  @behaviour Pea.API.Translator

  alias Pea.{Content, Error, Message, Model, Usage}
  alias Pea.API.Event
  alias Pea.API.SSE

  defmodule Block do
    @moduledoc """
    An in-progress content block in a `Pea.API.Messages.Translator` stream.
    """

    @enforce_keys [:index, :type]
    defstruct [
      :index,
      :type,
      :id,
      :name,
      :signature,
      parts: [],
      arguments: %{},
      redacted?: false,
      closed?: false
    ]

    @typedoc "An in-progress content block."
    @type t :: %__MODULE__{
            index: non_neg_integer(),
            type: :text | :thinking | :tool_call | :unknown,
            id: String.t() | nil,
            name: String.t() | nil,
            signature: String.t() | nil,
            parts: [binary()],
            arguments: %{optional(String.t()) => term()},
            redacted?: boolean(),
            closed?: boolean()
          }

    @doc "Concatenates the accumulated `parts` into a binary."
    @spec text(t()) :: binary()
    def text(%__MODULE__{parts: parts}), do: parts |> Enum.reverse() |> IO.iodata_to_binary()
  end

  @enforce_keys [:model, :errors]
  defstruct [
    :model,
    :errors,
    :timestamp,
    :request_id,
    :raw_stop_reason,
    :error,
    blocks: %{},
    raw_usage: %{},
    next_index: 0,
    stop_reason: :pending,
    started?: false
  ]

  @typedoc "The translator's state."
  @type t :: %__MODULE__{
          model: Model.t(),
          errors: module(),
          timestamp: DateTime.t(),
          request_id: String.t() | nil,
          raw_stop_reason: String.t() | nil,
          error: Error.t() | nil,
          blocks: %{optional(non_neg_integer()) => Block.t()},
          raw_usage: %{optional(String.t()) => term()},
          started?: boolean(),
          next_index: non_neg_integer(),
          stop_reason: Message.stop_reason()
        }

  @stop_reasons %{
    "end_turn" => :stop,
    "stop_sequence" => :stop,
    "max_tokens" => :max_tokens,
    "model_context_window_exceeded" => :context_overflow,
    "tool_use" => :tool_use,
    "refusal" => :refusal
  }

  @doc """
  Builds a translator for one response from one model.

  ## Options

    * `:errors` - required. The provider's `Pea.API.Errors` module.
    * `:timestamp` - the message's timestamp. Defaults to `DateTime.utc_now/0`.
    * `:request_id` - the provider's id for the request. Defaults to `nil`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> alias Pea.API.Messages.Translator
      iex> translator = Translator.new(model, errors: Pea.API.LocalMessages.Errors)
      iex> Translator.message(translator).stop_reason
      :pending
  """
  @spec new(Model.t(), keyword()) :: t()
  def new(%Model{} = model, opts) do
    %__MODULE__{
      model: model,
      errors: Keyword.fetch!(opts, :errors),
      timestamp: Keyword.get_lazy(opts, :timestamp, &DateTime.utc_now/0),
      request_id: opts[:request_id]
    }
  end

  @doc "Records the request id read from the response headers."
  @impl Pea.API.Translator
  @spec put_request_id(t(), String.t() | nil) :: t()
  def put_request_id(%__MODULE__{} = state, request_id) do
    %{state | request_id: request_id}
  end

  @doc "Translates SSE events in order and returns the `Pea.API.Event`s they produced."
  @impl Pea.API.Translator
  @spec translate(t(), [SSE.Event.t()]) :: {:ok, [Event.t()], t()} | {:error, Error.t(), t()}
  def translate(%__MODULE__{} = state, events) when is_list(events) do
    result =
      Enum.reduce_while(events, {:ok, [], state}, fn event, {:ok, acc, state} ->
        case translate_event(state, event) do
          {:ok, emitted, state} -> {:cont, {:ok, [emitted | acc], state}}
          {:error, error, state} -> {:halt, {:error, error, %{state | error: error}}}
        end
      end)

    with {:ok, batches, state} <- result do
      {:ok, batches |> Enum.reverse() |> Enum.concat(), state}
    end
  end

  @doc "Returns the message assembled so far."
  @impl Pea.API.Translator
  @spec message(t()) :: Message.Assistant.t()
  def message(%__MODULE__{} = state) do
    Message.assistant(content(state),
      model: state.model.id,
      provider: state.model.provider.name(),
      usage: usage(state),
      stop_reason: state.stop_reason,
      raw_stop_reason: state.raw_stop_reason,
      error: state.error,
      request_id: state.request_id,
      timestamp: state.timestamp
    )
  end

  @doc """
  Builds the final event.

      iex> alias Pea.API.Messages.Translator
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> {:error, :error, _partial, error} =
      ...>   model |> Translator.new(errors: Pea.API.LocalMessages.Errors) |> Translator.finish()
      iex> error.type
      :protocol
  """
  @impl Pea.API.Translator
  @spec finish(t(), Error.t() | nil) :: Event.t()
  def finish(state, error \\ nil)

  def finish(%__MODULE__{} = state, %Error{} = error) do
    kind = if error.type == :aborted, do: :aborted, else: :error
    stop_reason = if error.type == :aborted, do: :aborted, else: :error

    error_event(state, kind, stop_reason, error)
  end

  def finish(%__MODULE__{error: %Error{} = error} = state, nil) do
    error_event(state, :error, :error, error)
  end

  # No message_start is a wire that never spoke this protocol.
  def finish(%__MODULE__{stop_reason: :pending, started?: false} = state, nil) do
    error =
      Error.new(:protocol,
        message: "stream ended before message_start",
        request_id: state.request_id
      )

    error_event(state, :error, :error, error)
  end

  def finish(%__MODULE__{stop_reason: :pending} = state, nil) do
    error =
      Error.new(:truncated,
        message: "stream ended without a stop reason; the response was truncated",
        request_id: state.request_id,
        detail: %{blocks: map_size(state.blocks)}
      )

    error_event(state, :error, :error, error)
  end

  def finish(%__MODULE__{} = state, nil) do
    {:message_end, state.stop_reason, message(state)}
  end

  defp error_event(state, kind, stop_reason, error) do
    message = %{message(state) | stop_reason: stop_reason, error: error}

    {:error, kind, message, %{error | partial: message, request_id: request_id(state, error)}}
  end

  defp request_id(state, %Error{request_id: nil}), do: state.request_id
  defp request_id(_state, %Error{request_id: request_id}), do: request_id

  defp translate_event(state, %SSE.Event{data: "[DONE]"}), do: {:ok, [], state}

  defp translate_event(state, %SSE.Event{} = event) do
    case decode_data(event) do
      {:ok, payload} -> dispatch(state, payload["type"] || event.type, payload)
      {:error, error} -> {:error, error, state}
    end
  end

  defp decode_data(%SSE.Event{data: data} = event) do
    case JSON.decode(data) do
      {:ok, %{} = decoded} ->
        {:ok, decoded}

      _other ->
        {:error,
         Error.new(:protocol,
           message: "event data was not a JSON object",
           detail: %{event_type: event.type, data_bytes: byte_size(data)}
         )}
    end
  end

  defp dispatch(state, "message_start", payload), do: message_start(state, payload)
  defp dispatch(state, "content_block_start", payload), do: block_start(state, payload)
  defp dispatch(state, "content_block_delta", payload), do: block_delta(state, payload)
  defp dispatch(state, "content_block_stop", payload), do: block_stop(state, payload)
  defp dispatch(state, "message_delta", payload), do: message_delta(state, payload)
  defp dispatch(state, "error", payload), do: {:error, stream_error(state, payload), state}
  defp dispatch(state, _unknown, _payload), do: {:ok, [], state}

  defp message_start(state, payload) do
    message = payload["message"] || %{}

    {:ok, [],
     %{state | raw_usage: merge_usage(state.raw_usage, message["usage"]), started?: true}}
  end

  defp signature(%{"signature" => signature}) when is_binary(signature), do: signature
  defp signature(_block), do: nil

  defp block_start(state, payload) do
    case payload["content_block"] do
      %{"type" => "text"} ->
        {state, block} = open(state, index(payload), :text, [])
        {:ok, [{:text_start, block.index}], state}

      %{"type" => "thinking"} = block ->
        {state, opened} = open(state, index(payload), :thinking, signature: signature(block))
        {:ok, [{:thinking_start, opened.index}], state}

      %{"type" => "redacted_thinking"} = block ->
        {state, opened} = open(state, index(payload), :thinking, redacted?: true)
        state = append(state, index(payload), data(block["data"]))
        {:ok, [{:thinking_start, opened.index}], state}

      %{"type" => "tool_use", "id" => id, "name" => name}
      when is_binary(id) and is_binary(name) ->
        {state, block} = open(state, index(payload), :tool_call, id: id, name: name)
        {:ok, [{:toolcall_start, block.index}], state}

      _other ->
        {state, _block} = open(state, index(payload), :unknown, [])
        {:ok, [], state}
    end
  end

  defp block_delta(state, payload) do
    case payload["delta"] do
      %{"type" => "text_delta", "text" => text} when is_binary(text) ->
        text_delta(state, index(payload), text)

      %{"type" => "thinking_delta", "thinking" => text} when is_binary(text) ->
        thinking_delta(state, index(payload), text)

      %{"type" => "signature_delta", "signature" => signature} when is_binary(signature) ->
        {:ok, [], put_signature(state, index(payload), signature)}

      %{"type" => "input_json_delta", "partial_json" => fragment} when is_binary(fragment) ->
        tool_delta(state, index(payload), fragment)

      _other ->
        {:ok, [], state}
    end
  end

  defp text_delta(state, wire_index, text) do
    case Map.fetch(state.blocks, wire_index) do
      {:ok, %Block{type: :text} = block} ->
        {:ok, [{:text_delta, block.index, text}], append(state, wire_index, text)}

      :error ->
        {state, block} = open(state, wire_index, :text, [])
        events = [{:text_start, block.index}, {:text_delta, block.index, text}]
        {:ok, events, append(state, wire_index, text)}

      {:ok, _other_kind} ->
        {:ok, [], state}
    end
  end

  defp thinking_delta(state, wire_index, text) do
    case Map.fetch(state.blocks, wire_index) do
      {:ok, %Block{type: :thinking} = block} ->
        {:ok, [{:thinking_delta, block.index, text}], append(state, wire_index, text)}

      :error ->
        {state, block} = open(state, wire_index, :thinking, [])
        events = [{:thinking_start, block.index}, {:thinking_delta, block.index, text}]
        {:ok, events, append(state, wire_index, text)}

      {:ok, _other_kind} ->
        {:ok, [], state}
    end
  end

  defp tool_delta(state, wire_index, fragment) do
    case Map.fetch(state.blocks, wire_index) do
      {:ok, %Block{type: :tool_call} = block} ->
        {:ok, tool_delta_events(block, fragment), append(state, wire_index, fragment)}

      _other ->
        error =
          Error.new(:protocol,
            message: "input_json_delta for a block that never started, so its id is unknown",
            detail: %{content_block_index: wire_index}
          )

        {:error, error, state}
    end
  end

  defp tool_delta_events(_block, ""), do: []
  defp tool_delta_events(block, fragment), do: [{:toolcall_delta, block.index, fragment}]

  defp block_stop(state, payload) do
    wire_index = index(payload)

    case Map.fetch(state.blocks, wire_index) do
      {:ok, block} -> close(state, wire_index, block)
      :error -> {:ok, [], state}
    end
  end

  defp close(state, wire_index, %Block{type: :text} = block) do
    {:ok, [{:text_end, block.index, Block.text(block)}], mark_closed(state, wire_index)}
  end

  defp close(state, wire_index, %Block{type: :thinking} = block) do
    {:ok, [{:thinking_end, block.index, Block.text(block)}], mark_closed(state, wire_index)}
  end

  defp close(state, wire_index, %Block{type: :tool_call} = block) do
    block = %{block | arguments: parse_arguments(Block.text(block)), closed?: true}
    state = %{state | blocks: Map.put(state.blocks, wire_index, block)}

    {:ok, [{:toolcall_end, block.index, tool_call(block)}], state}
  end

  defp close(state, wire_index, %Block{type: :unknown}) do
    {:ok, [], mark_closed(state, wire_index)}
  end

  defp parse_arguments(json) do
    case JSON.decode(json) do
      {:ok, arguments} when is_map(arguments) -> arguments
      _other -> %{}
    end
  end

  defp message_delta(state, payload) do
    state = %{state | raw_usage: merge_usage(state.raw_usage, payload["usage"])}

    case payload["delta"] do
      %{"stop_reason" => raw} when is_binary(raw) ->
        {:ok, [], %{state | stop_reason: map_stop_reason(raw), raw_stop_reason: raw}}

      _other ->
        {:ok, [], state}
    end
  end

  defp map_stop_reason(raw), do: Map.get(@stop_reasons, raw, :error)

  defp stream_error(state, payload) do
    error = payload["error"] || %{}

    Error.new(state.errors.parse(error["type"]) || :stream_exception,
      provider_code: error["type"],
      message:
        error["message"] || "#{state.model.provider.name()} sent an error event mid-stream",
      detail: %{error_type: error["type"]}
    )
  end

  # Usage in Messages SSE is cumulative, so merge last-wins per key rather than
  # summing. Map.merge over the raw wire map keeps a key absent from a later
  # frame instead of reverting it to zero.
  defp merge_usage(raw_usage, usage) when is_map(usage), do: Map.merge(raw_usage, usage)
  defp merge_usage(raw_usage, _usage), do: raw_usage

  # nil rather than a zeroed struct when nothing arrived: a usage of all zeroes and
  # an absent usage are different facts, and only the first should be believed.
  defp usage(%__MODULE__{raw_usage: raw}) when map_size(raw) == 0, do: nil

  defp usage(%__MODULE__{raw_usage: raw}) do
    Usage.new(
      input: tokens(raw["input_tokens"]),
      output: tokens(raw["output_tokens"]),
      cache_read: tokens(raw["cache_read_input_tokens"]),
      cache_write: tokens(raw["cache_creation_input_tokens"]),
      reasoning: tokens(raw["reasoning_output_tokens"])
    )
  end

  defp tokens(count) when is_integer(count) and count >= 0, do: count
  defp tokens(_count), do: 0

  defp content(state) do
    state.blocks
    |> Map.values()
    |> Enum.sort_by(& &1.index)
    |> Enum.flat_map(&to_content/1)
  end

  defp to_content(%Block{type: :text} = block), do: [Content.text(Block.text(block))]

  defp to_content(%Block{type: :thinking} = block) do
    [
      Content.thinking(Block.text(block),
        signature: block.signature,
        redacted?: block.redacted?
      )
    ]
  end

  defp to_content(%Block{type: :tool_call} = block), do: [tool_call(block)]
  defp to_content(%Block{type: :unknown}), do: []

  defp tool_call(%Block{} = block), do: Content.tool_call(block.id, block.name, block.arguments)

  # Assigns 0..n-1 in appearance order rather than trusting the wire's index,
  # which llama.cpp can emit out of order.
  defp open(state, wire_index, type, fields) do
    block = struct!(%Block{index: state.next_index, type: type}, fields)

    state = %{
      state
      | blocks: Map.put(state.blocks, wire_index, block),
        next_index: state.next_index + 1
    }

    {state, block}
  end

  defp append(state, wire_index, part) do
    update_block(state, wire_index, &%{&1 | parts: [part | &1.parts]})
  end

  defp put_signature(state, wire_index, signature) do
    case Map.fetch(state.blocks, wire_index) do
      {:ok, %Block{type: :thinking}} ->
        update_block(state, wire_index, &%{&1 | signature: signature})

      _other ->
        state
    end
  end

  defp mark_closed(state, wire_index) do
    update_block(state, wire_index, &%{&1 | closed?: true})
  end

  defp update_block(state, wire_index, fun) do
    %{state | blocks: Map.update!(state.blocks, wire_index, fun)}
  end

  defp data(data) when is_binary(data), do: data
  defp data(_data), do: ""

  defp index(payload) do
    case payload["index"] do
      index when is_integer(index) -> index
      _other -> 0
    end
  end
end
