defmodule Pea.Tool.Arguments do
  @moduledoc false
  # Validates tool arguments and structured outputs against JSON Schemas with JSV.
  #
  # Built schemas are cached in `:persistent_term` keyed by the schema map itself
  # (not the tool module, since `c:Pea.Tool.spec/1` can vary with options).

  @summaries [:properties, :items, :prefixItems, :additionalProperties]

  @doc """
  Validates `arguments` against `schema`.

  Drops top-level keys with `nil` values before validation so JSON `null` is
  treated as omitted. Returns `{:error, message}` with one line per validation
  error.
  """
  @spec validate(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def validate(schema, arguments) when is_map(schema) and is_map(arguments) do
    arguments = Map.reject(arguments, fn {_key, value} -> is_nil(value) end)

    case JSV.validate(arguments, build!(schema)) do
      {:ok, arguments} -> {:ok, arguments}
      {:error, error} -> {:error, "invalid arguments:\n" <> describe(error)}
    end
  end

  @doc """
  Validates a tool's structured output `data` against `schema`.
  """
  @spec validate_output(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def validate_output(schema, data) when is_map(schema) and is_map(data) do
    case JSV.validate(data, build!(schema)) do
      {:ok, data} -> {:ok, data}
      {:error, error} -> {:error, describe(error)}
    end
  end

  @doc """
  Builds `schema` into a `t:JSV.Root.t/0` and caches it in `:persistent_term`.

  Raises `JSV.BuildError` if `schema` is invalid.
  """
  @spec build!(map()) :: JSV.Root.t()
  def build!(schema) when is_map(schema) do
    key = {__MODULE__, cache_key(schema)}

    case :persistent_term.get(key, nil) do
      nil ->
        root = JSV.build!(schema)
        :persistent_term.put(key, root)
        root

      root ->
        root
    end
  end

  defp cache_key(%{} = map) do
    for {k, v} <- map, not (k == "description" and is_binary(v)), into: %{} do
      {k, cache_key(v)}
    end
  end

  defp cache_key(list) when is_list(list), do: Enum.map(list, &cache_key/1)
  defp cache_key(other), do: other

  defp describe(error) do
    all =
      for detail <- JSV.normalize_error(error).details,
          item <- detail.errors,
          do: {item.kind, error_location(detail, item), item.message}

    # JSV emits a parent summary alongside the specific field error.
    lines =
      case Enum.reject(all, fn {kind, _location, _message} -> kind in @summaries end) do
        [] -> all
        lines -> lines
      end

    # Sort field errors by path first, followed by root (`"#"`) errors.
    lines
    |> Enum.sort_by(fn {kind, location, _} ->
      {location == "#", location, kind == :boolean_schema}
    end)
    |> Enum.map_join("\n", &line/1)
  end

  # The message already names the rejected key. Report it on its owning object.
  defp error_location(detail, %{kind: :boolean_schema, ctx: %{property: _}}) do
    detail.instanceLocation |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")
  end

  defp error_location(detail, _item), do: detail.instanceLocation

  defp line({_, "#", message}), do: message
  defp line({_, "#/" <> path, message}), do: ~s("#{path}": #{message})
end
