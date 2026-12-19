defmodule Pea.Session.Codec do
  @moduledoc """
  Encodes `t:Pea.Session.Entry.t/0` structs into JSON-compatible string-keyed
  maps and decodes them back.

  `decode/1` is the inverse of `encode/1` for all fields except `:detail` and
  `:partial` on `Pea.Error`, which `encode/1` omits and `decode/1` restores as
  `nil`.

      iex> entry = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", message: Pea.Message.user("hi", timestamp: nil)
      ...> )
      iex> json = entry |> Pea.Session.Codec.encode() |> JSON.encode!()
      iex> {:ok, decoded} = json |> JSON.decode!() |> Pea.Session.Codec.decode()
      iex> decoded == entry
      true

  ## Format

  Every encoded entry is a string-keyed map with `"type"`, `"session_id"`, and
  `"seq"` (a non-negative integer), plus type-specific keys:

  | `"type"` | Additional keys |
  |---|---|
  | `"user_message"`, `"assistant_message"` | `"message"` |
  | `"tool_result"` | `"tool_call_id"`, `"name"`, `"content"`, `"error?"` |
  | `"compaction"` | `"summary"`, `"strategy"`, `"usage"` |
  | `"error"` | `"error"`, `"phase"` |
  | `"interruption"` | *(none)* |
  | `"notification"` | `"source"`, `"content"`, `"timestamp"` |
  """

  alias Pea.Content
  alias Pea.Message
  alias Pea.Session.Entry
  alias Pea.Usage

  defmodule DecodeError do
    @moduledoc """
    Exception returned by `Pea.Session.Codec.decode/1` when a stored entry map
    cannot be decoded.

    `:field` names the offending key, `:value` holds the rejected value, and
    `:message` describes the failure.
    """

    defexception [:message, :field, :value]

    @typedoc "A decode error exception."
    @type t :: %__MODULE__{message: String.t(), field: String.t(), value: term()}
  end

  @entry_types %{
    "user_message" => Entry.UserMessage,
    "assistant_message" => Entry.AssistantMessage,
    "tool_result" => Entry.ToolResult,
    "compaction" => Entry.Compaction,
    "error" => Entry.Error,
    "interruption" => Entry.Interruption,
    "notification" => Entry.Notification
  }

  @error_types ~w(missing_credentials http stream_exception protocol transport timeout aborted crash compactor
                   context_overflow rate_limited overloaded server_error)a
  @stop_reasons ~w(pending stop max_tokens context_overflow tool_use refusal error aborted)a

  @error_types_by_string Map.new(@error_types, &{Atom.to_string(&1), &1})
  @stop_reasons_by_string Map.new(@stop_reasons, &{Atom.to_string(&1), &1})

  @doc false
  @spec error_types() :: [Pea.Error.type()]
  def error_types, do: @error_types

  @doc false
  @spec stop_reasons() :: [Message.stop_reason()]
  def stop_reasons, do: @stop_reasons

  @doc false
  @spec entry_types() :: %{optional(String.t()) => module()}
  def entry_types, do: @entry_types

  @doc """
  Encodes a `t:Pea.Session.Entry.t/0` into a JSON-compatible string-keyed map.

  `Pea.Content.Image` `:data` bytes are base64-encoded, `DateTime` values are
  formatted as ISO 8601 strings, and `Pea.Error` `:detail` and `:partial`
  fields are omitted.

  Raises `ArgumentError` if an assistant message's `:provider` is neither a
  string nor `nil`.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", message: Pea.Message.user("hi", timestamp: nil)
      ...> )
      iex> encoded = Pea.Session.Codec.encode(entry)
      iex> {encoded["type"], encoded["session_id"], encoded["message"]["role"]}
      {"user_message", "s1", "user"}
  """
  @spec encode(Entry.t()) :: map()
  def encode(%Entry.UserMessage{} = entry) do
    entry |> base() |> Map.put("message", encode_message(entry.message))
  end

  def encode(%Entry.AssistantMessage{} = entry) do
    entry |> base() |> Map.put("message", encode_message(entry.message))
  end

  def encode(%Entry.ToolResult{} = entry) do
    entry
    |> base()
    |> Map.merge(%{
      "tool_call_id" => entry.tool_call_id,
      "name" => entry.name,
      "content" => Enum.map(entry.content, &encode_block/1),
      "error?" => entry.error?
    })
  end

  def encode(%Entry.Compaction{} = entry) do
    entry
    |> base()
    |> Map.merge(%{
      "summary" => entry.summary,
      "strategy" => entry.strategy,
      "usage" => encode_usage(entry.usage)
    })
  end

  def encode(%Entry.Error{} = entry) do
    entry
    |> base()
    |> Map.merge(%{"error" => encode_error(entry.error), "phase" => entry.phase})
  end

  def encode(%Entry.Interruption{} = entry), do: base(entry)

  def encode(%Entry.Notification{} = entry) do
    entry
    |> base()
    |> Map.merge(%{
      "source" => entry.source,
      "content" => Enum.map(entry.content, &encode_block/1),
      "timestamp" => encode_timestamp(entry.timestamp)
    })
  end

  @doc """
  Decodes a string-keyed map into a `t:Pea.Session.Entry.t/0`.

  Returns `{:ok, entry}` or `{:error, %Pea.Session.Codec.DecodeError{}}`.

  ## Examples

      iex> entry = Pea.Session.Entry.tool_result(
      ...>   session_id: "s1", tool_call_id: "c1", name: "read", content: "defmodule Pea.MixProject"
      ...> )
      iex> {:ok, decoded} = entry |> Pea.Session.Codec.encode() |> Pea.Session.Codec.decode()
      iex> decoded == entry
      true

      iex> {:error, error} = Pea.Session.Codec.decode(%{"type" => "wat"})
      iex> {error.field, error.value}
      {"type", "wat"}
  """
  @spec decode(map()) :: {:ok, Entry.t()} | {:error, DecodeError.t()}
  def decode(map) when is_map(map) do
    {:ok, decode!(map)}
  rescue
    error in DecodeError -> {:error, error}
  end

  defp decode!(map) when is_map(map) do
    map |> lookup(@entry_types, "type") |> decode_entry(map)
  end

  defp decode_entry(Entry.UserMessage, map) do
    struct!(Entry.UserMessage, common(map) ++ [message: decode_message(map["message"])])
  end

  defp decode_entry(Entry.AssistantMessage, map) do
    struct!(Entry.AssistantMessage, common(map) ++ [message: decode_message(map["message"])])
  end

  defp decode_entry(Entry.ToolResult, map) do
    struct!(
      Entry.ToolResult,
      common(map) ++
        [
          tool_call_id: required(map, "tool_call_id"),
          name: required(map, "name"),
          content: tool_result_content(map),
          error?: boolean(map, "error?", false)
        ]
    )
  end

  defp decode_entry(Entry.Compaction, map) do
    struct!(
      Entry.Compaction,
      common(map) ++
        [
          summary: required(map, "summary"),
          strategy: required(map, "strategy"),
          usage: decode_usage(map["usage"])
        ]
    )
  end

  defp decode_entry(Entry.Error, map) do
    struct!(
      Entry.Error,
      common(map) ++ [error: required_error(map), phase: string(map, "phase", nil)]
    )
  end

  defp decode_entry(Entry.Interruption, map) do
    struct!(Entry.Interruption, common(map))
  end

  defp decode_entry(Entry.Notification, map) do
    struct!(
      Entry.Notification,
      common(map) ++
        [
          source: required(map, "source"),
          content: decode_content_list(map),
          timestamp: decode_timestamp(map["timestamp"])
        ]
    )
  end

  defp required_error(map) do
    case map["error"] do
      %{} = error ->
        decode_error(error)

      other ->
        raise DecodeError,
          message: "error entry carries no error: #{inspect(other)}",
          field: "error",
          value: other
    end
  end

  defp encode_message(%Message.User{} = message) do
    %{
      "role" => "user",
      "content" => Enum.map(message.content, &encode_block/1),
      "timestamp" => encode_timestamp(message.timestamp)
    }
  end

  defp encode_message(%Message.Assistant{} = message) do
    %{
      "role" => "assistant",
      "content" => Enum.map(message.content, &encode_block/1),
      "model" => message.model,
      "provider" => encode_name(message.provider),
      "usage" => encode_usage(message.usage),
      "stop_reason" => encode_atom(message.stop_reason),
      "raw_stop_reason" => message.raw_stop_reason,
      "error" => encode_error(message.error),
      "request_id" => message.request_id,
      "timestamp" => encode_timestamp(message.timestamp)
    }
  end

  # Build struct literals directly so a nil `timestamp` is not replaced with
  # `DateTime.utc_now/0` by `Pea.Message` constructors.
  defp decode_message(%{"role" => "user"} = map) do
    %Message.User{
      content: decode_content_list(map),
      timestamp: decode_timestamp(map["timestamp"])
    }
  end

  defp decode_message(%{"role" => "assistant"} = map) do
    %Message.Assistant{
      content: decode_content_list(map),
      model: string(map, "model", nil),
      provider: string(map, "provider", nil),
      usage: decode_usage(map["usage"]),
      stop_reason: lookup(map, @stop_reasons_by_string, "stop_reason"),
      raw_stop_reason: string(map, "raw_stop_reason", nil),
      error: decode_error(map["error"]),
      request_id: string(map, "request_id", nil),
      timestamp: decode_timestamp(map["timestamp"])
    }
  end

  defp decode_message(other) do
    raise DecodeError,
      message: "not a message: #{inspect(other)}",
      field: "role",
      value: if(is_map(other), do: other["role"], else: other)
  end

  defp encode_block(%Content.Text{} = block) do
    %{"type" => "text", "text" => block.text}
  end

  defp encode_block(%Content.Thinking{} = block) do
    %{
      "type" => "thinking",
      "thinking" => block.thinking,
      "signature" => block.signature,
      "redacted?" => block.redacted?
    }
  end

  defp encode_block(%Content.ToolCall{} = block) do
    %{
      "type" => "tool_call",
      "id" => block.id,
      "name" => block.name,
      "arguments" => block.arguments
    }
  end

  defp encode_block(%Content.Image{} = block) do
    %{"type" => "image", "data" => Base.encode64(block.data), "mime_type" => block.mime_type}
  end

  # Logs written before tool results kept their blocks hold the text as a string.
  defp tool_result_content(%{"content" => blocks}) when is_list(blocks),
    do: Enum.map(blocks, &decode_block!/1)

  defp tool_result_content(%{"content" => text}) when is_binary(text), do: [Content.text(text)]

  defp tool_result_content(map) do
    raise DecodeError,
      message: "content is not a list of blocks or a string: #{inspect(map["content"])}",
      field: "content",
      value: map["content"]
  end

  defp decode_content_list(map) do
    map |> list("content", []) |> Enum.map(&decode_block!/1)
  end

  defp decode_block!(%{"type" => "text"} = map) do
    %Content.Text{text: required(map, "text")}
  end

  defp decode_block!(%{"type" => "thinking"} = map) do
    %Content.Thinking{
      thinking: required(map, "thinking"),
      signature: string(map, "signature", nil),
      redacted?: boolean(map, "redacted?", false)
    }
  end

  defp decode_block!(%{"type" => "tool_call"} = map) do
    %Content.ToolCall{
      id: required(map, "id"),
      name: required(map, "name"),
      arguments: object(map, "arguments", %{})
    }
  end

  defp decode_block!(%{"type" => "image"} = map) do
    %Content.Image{data: decode64(map["data"], "data"), mime_type: required(map, "mime_type")}
  end

  defp decode_block!(other) do
    raise DecodeError,
      message: "not a content block: #{inspect(other)}",
      field: "type",
      value: if(is_map(other), do: other["type"], else: other)
  end

  defp decode64(value, field) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, bytes} -> bytes
      :error -> raise DecodeError, message: "#{field} is not base64", field: field, value: value
    end
  end

  defp decode64(value, field) do
    raise DecodeError, message: "#{field} is not a string", field: field, value: value
  end

  defp encode_usage(nil), do: nil

  defp encode_usage(%Usage{} = usage) do
    %{
      "input" => usage.input,
      "output" => usage.output,
      "cache_read" => usage.cache_read,
      "cache_write" => usage.cache_write,
      "reasoning" => usage.reasoning
    }
  end

  defp decode_usage(nil), do: nil

  defp decode_usage(map) when is_map(map) do
    %Usage{
      input: integer(map, "input", 0),
      output: integer(map, "output", 0),
      cache_read: integer(map, "cache_read", 0),
      cache_write: integer(map, "cache_write", 0),
      reasoning: integer(map, "reasoning", 0)
    }
  end

  defp decode_usage(other) do
    raise DecodeError,
      message: "usage is not a map: #{inspect(other)}",
      field: "usage",
      value: other
  end

  # `detail` is `term()` (may contain non-JSON terms) and `partial` is an
  # assistant message stored as its own entry in the log.
  defp encode_error(nil), do: nil

  defp encode_error(%Pea.Error{} = error) do
    %{
      "type" => encode_atom(error.type),
      "status" => error.status,
      "provider_code" => error.provider_code,
      "message" => error.message,
      "request_id" => error.request_id
    }
  end

  defp decode_error(nil), do: nil

  defp decode_error(map) when is_map(map) do
    %Pea.Error{
      type: error_type(map),
      status: integer(map, "status", nil),
      provider_code: string(map, "provider_code", nil),
      message: string(map, "message", nil),
      request_id: string(map, "request_id", nil)
    }
  end

  defp decode_error(other) do
    raise DecodeError,
      message: "error is not a map: #{inspect(other)}",
      field: "error",
      value: other
  end

  # Logs written before `:context_overflow` was an error type carry a
  # `"context_overflow"` boolean instead.
  defp error_type(%{"context_overflow" => true}), do: :context_overflow
  defp error_type(map), do: lookup(map, @error_types_by_string, "type")

  defp base(entry) do
    %{
      "type" => Atom.to_string(entry.type),
      "session_id" => entry.session_id,
      "seq" => entry.seq
    }
  end

  defp common(map) do
    [
      session_id: required(map, "session_id"),
      seq: seq(map)
    ]
  end

  defp seq(map) do
    case map["seq"] do
      seq when is_integer(seq) and seq >= 0 ->
        seq

      other ->
        raise DecodeError,
          message: "seq is missing or not a non-negative integer: #{inspect(other)}",
          field: "seq",
          value: other
    end
  end

  # `@enforce_keys` only checks that a key was passed to `struct!/2`, not that
  # its value is non-nil; validate required strings here so `DecodeError` names
  # the missing field.
  defp required(map, field) do
    case map[field] do
      value when is_binary(value) ->
        value

      other ->
        raise DecodeError,
          message: "#{field} is missing or not a string: #{inspect(other)}",
          field: field,
          value: other
    end
  end

  defp boolean(map, field, default), do: typed(map, field, default, &is_boolean/1, "a boolean")
  defp integer(map, field, default), do: typed(map, field, default, &is_integer/1, "an integer")
  defp list(map, field, default), do: typed(map, field, default, &is_list/1, "a list")
  defp string(map, field, default), do: typed(map, field, default, &is_binary/1, "a string")
  defp object(map, field, default), do: typed(map, field, default, &is_map/1, "a map")

  defp typed(map, field, default, type?, description) do
    value = map[field]

    cond do
      is_nil(value) ->
        default

      type?.(value) ->
        value

      true ->
        raise DecodeError,
          message: "#{field} is not #{description}: #{inspect(value)}",
          field: field,
          value: value
    end
  end

  defp encode_atom(nil), do: nil
  defp encode_atom(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp encode_timestamp(nil), do: nil
  defp encode_timestamp(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp decode_timestamp(nil), do: nil

  defp decode_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, at, _offset} ->
        at

      {:error, reason} ->
        raise DecodeError,
          message: "timestamp is not ISO 8601 (#{inspect(reason)})",
          field: "timestamp",
          value: raw
    end
  end

  defp decode_timestamp(raw) do
    raise DecodeError, message: "timestamp is not a string", field: "timestamp", value: raw
  end

  # Provider names are an open set, so reject non-strings on encode rather than
  # stringifying modules or atoms into the log.
  defp encode_name(nil), do: nil
  defp encode_name(name) when is_binary(name), do: name

  defp encode_name(other) do
    raise ArgumentError,
          "a persisted provider name must be a string, got #{inspect(other)} — " <>
            "stamp c:Pea.API.Provider.name/0 rather than the module or an atom"
  end

  # Whitelist lookup so persisted strings never reach `String.to_atom/1`.
  defp lookup(map, known, field) do
    raw = map[field]

    case known do
      %{^raw => value} ->
        value

      _ ->
        raise DecodeError,
          message: "unknown #{field}: #{inspect(raw)}",
          field: field,
          value: raw
    end
  end
end
