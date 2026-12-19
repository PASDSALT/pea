defmodule Pea.API.Event do
  @moduledoc """
  Events delivered during a streaming model call.

  The caller receives messages of the form `{:pea, ref, event}`, where `ref` is
  `stream.ref` from `t:Pea.API.Stream.t/0`.

  ## Events

      {:text_start, index}
      {:text_delta, index, delta}
      {:text_end, index, text}

      {:thinking_start, index}
      {:thinking_delta, index, delta}
      {:thinking_end, index, text}

      {:toolcall_start, index}
      {:toolcall_delta, index, delta}          # raw JSON fragment
      {:toolcall_end, index, tool_call}        # parsed Pea.Content.ToolCall

      {:message_end, stop_reason, message}         # terminal
      {:error, :error | :aborted, partial, error}  # terminal

  ## Delivery

  Exactly one terminal event arrives per stream. Events arrive in emission order.
  """

  alias Pea.{Content, Error, Message}

  @typedoc "The position of a content block in the finished message's content list."
  @type index :: non_neg_integer()

  @typedoc "Any event a stream delivers."
  @type t ::
          {:text_start, index()}
          | {:text_delta, index(), String.t()}
          | {:text_end, index(), String.t()}
          | {:thinking_start, index()}
          | {:thinking_delta, index(), String.t()}
          | {:thinking_end, index(), String.t()}
          | {:toolcall_start, index()}
          | {:toolcall_delta, index(), String.t()}
          | {:toolcall_end, index(), Content.ToolCall.t()}
          | {:message_end, Message.stop_reason(), Message.Assistant.t()}
          | {:error, :error | :aborted, Message.Assistant.t(), Error.t()}

  @typedoc "A full event message."
  @type message :: {:pea, reference(), t()}

  @doc """
  Returns `true` for `:message_end` and `:error` events.

  ## Examples

      iex> Pea.API.Event.terminal?({:message_end, :stop, Pea.Message.assistant([], [])})
      true

      iex> Pea.API.Event.terminal?({:text_delta, 0, "hi"})
      false
  """
  @spec terminal?(t()) :: boolean()
  def terminal?({:message_end, _stop_reason, _message}), do: true
  def terminal?({:error, _kind, _message, _error}), do: true
  def terminal?(_event), do: false
end
