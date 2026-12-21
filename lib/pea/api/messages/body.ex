defmodule Pea.API.Messages.Body do
  @moduledoc """
  Builds the JSON body of a Messages API streaming request.

      context = Pea.API.Context.new(system: "Be brief.", messages: [Pea.Message.user("hi")])
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 1024)
      Pea.API.Messages.Body.build_body(context, model)
      # => %{
      #      "model" => "qwen3-8b",
      #      "system" => "Be brief.",
      #      "messages" => [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]}],
      #      "max_tokens" => 1024,
      #      "stream" => true
      #    }
  """

  alias Pea.{Content, Message, Model}
  alias Pea.API.{Context, ToolDecl}

  @empty_placeholder "<empty>"

  @doc """
  Builds the request body as a string-keyed map for `JSON.encode!/1`.

  `context.system` is omitted when `nil` or `""`. `context.tools` is omitted
  when `[]`. Consecutive `Pea.Message.ToolResult` messages are grouped into one
  `"user"` message of `"tool_result"` blocks. A message with `[]` content or a
  `%Pea.Content.Text{text: ""}` block is sent as a text block containing
  `"<empty>"`.

  ## Options

  Read from the model's `opts`:

    * `:max_tokens` - output ceiling. Defaults to `#{Pea.Model.default_output_limit()}`.
    * `:temperature`, `:top_p`, `:stop_sequences` - omitted when not given.
    * `:thinking` - the `thinking` object, e.g.
      `%{"type" => "enabled", "budget_tokens" => 1024}`. Omitted when not given.
    * `:extra_body` - a string-keyed map merged in last. Catch-all for
      provider-specific options.

  ## Examples

      iex> context = Pea.API.Context.new(system: "Be brief.", messages: [Pea.Message.user("hi")])
      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> body = Pea.API.Messages.Body.build_body(context, model)
      iex> body["messages"]
      [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]}]
      iex> body["system"]
      "Be brief."
      iex> {body["stream"], Map.has_key?(body, "tools")}
      {true, false}
  """
  @spec build_body(Context.t(), Model.t()) :: map()
  def build_body(%Context{} = context, %Model{opts: opts} = model) do
    %{
      "model" => model.id,
      "messages" => encode_messages(context.messages),
      "max_tokens" => Model.output_limit(model),
      "stream" => true
    }
    |> put_unless_nil("system", system(context.system))
    |> put_unless_nil("tools", tools(context.tools))
    |> put_unless_nil("temperature", opts[:temperature])
    |> put_unless_nil("top_p", opts[:top_p])
    |> put_unless_nil("stop_sequences", opts[:stop_sequences])
    |> put_unless_nil("thinking", opts[:thinking])
    |> Map.merge(opts[:extra_body] || %{})
  end

  defp system(nil), do: nil
  defp system(""), do: nil
  defp system(system) when is_binary(system), do: system

  defp tools([]), do: nil
  defp tools(tools) when is_list(tools), do: Enum.map(tools, &tool_spec/1)

  defp tool_spec(%ToolDecl{} = tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "input_schema" => tool.input_schema
    }
  end

  defp encode_messages(messages) do
    messages
    |> Enum.chunk_by(&is_struct(&1, Message.ToolResult))
    |> Enum.flat_map(fn
      [%Message.ToolResult{} | _] = results ->
        [%{"role" => "user", "content" => Enum.map(results, &tool_result_block/1)}]

      others ->
        Enum.map(others, &encode_message/1)
    end)
  end

  defp encode_message(%Message.User{content: content}) do
    %{"role" => "user", "content" => content_blocks(content)}
  end

  defp encode_message(%Message.Assistant{content: content}) do
    %{"role" => "assistant", "content" => content_blocks(content)}
  end

  defp tool_result_block(%Message.ToolResult{} = result) do
    %{"type" => "tool_result", "tool_use_id" => result.tool_call_id}
    |> Map.put("content", content_blocks(result.content))
    |> put_unless_nil("is_error", if(result.error?, do: true))
  end

  defp content_blocks([]), do: [text_block(@empty_placeholder)]
  defp content_blocks(content) when is_list(content), do: Enum.map(content, &content_block/1)

  defp content_block(%Content.Text{text: ""}), do: text_block(@empty_placeholder)
  defp content_block(%Content.Text{text: text}), do: text_block(text)

  defp content_block(%Content.Thinking{redacted?: true} = thinking) do
    %{"type" => "redacted_thinking", "data" => thinking.thinking}
  end

  defp content_block(%Content.Thinking{} = thinking) do
    %{"type" => "thinking", "thinking" => thinking.thinking}
    |> put_unless_nil("signature", thinking.signature)
  end

  defp content_block(%Content.ToolCall{} = call) do
    %{
      "type" => "tool_use",
      "id" => call.id,
      "name" => call.name,
      "input" => call.arguments
    }
  end

  defp content_block(%Content.Image{} = image) do
    %{
      "type" => "image",
      "source" => %{
        "type" => "base64",
        "media_type" => image.mime_type,
        "data" => Base.encode64(image.data)
      }
    }
  end

  defp text_block(text), do: %{"type" => "text", "text" => text}

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)
end
