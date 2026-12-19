defmodule Pea.Core.Effect do
  @moduledoc """
  Defines the effects emitted from `Pea.Core.step/2`.

  The effects for a user message that starts a turn:

      [
        {:emit, [%Pea.Session.Entry.UserMessage{}]},  # update session log
        :call_model                                   # call the model with the state's context
      ]

  The effects for a model message that contains tool calls:

      [
        {:emit, [%Pea.Session.Entry.AssistantMessage{}]},
        {:run_tools, [%Pea.Content.ToolCall{}]}       # answered with {:tool_results, results}
      ]
  """

  alias Pea.Content
  alias Pea.Error
  alias Pea.Session.Entry

  @typedoc "New entries added to the session log."
  @type emit :: {:emit, [Entry.t()]}

  @typedoc "Call the model with the state's context and model."
  @type call_model :: :call_model

  @typedoc "Run these tool calls."
  @type run_tools :: {:run_tools, [Content.ToolCall.t()]}

  @typedoc "Compact the state's context."
  @type compact :: :compact

  @typedoc "End the turn."
  @type halt :: {:halt, halt_reason()}

  @typedoc "Why a turn ended."
  @type halt_reason ::
          :stop
          | :max_tokens
          | :context_overflow
          | :refusal
          | :aborted
          | {:error, Error.t()}

  @typedoc "Any effect a step can return."
  @type t :: emit() | call_model() | run_tools() | compact() | halt()
end
