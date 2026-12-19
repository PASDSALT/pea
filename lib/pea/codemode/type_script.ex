defmodule Pea.Codemode.TypeScript do
  @moduledoc """
  Renders a JSON Schema as a TypeScript type expression.

      iex> Pea.Codemode.TypeScript.render(%{
      ...>   "type" => "object",
      ...>   "properties" => %{"path" => %{"type" => "string"}, "limit" => %{"type" => "integer"}},
      ...>   "required" => ["path"]
      ...> })
      "{limit?: number, path: string}"

  ## Types

  | Schema                            | Type                        |
  | --------------------------------- | --------------------------- |
  | `string`                          | `string`                    |
  | `number`, `integer`               | `number`                    |
  | `boolean`, `null`                 | `boolean`, `null`           |
  | `const`, `enum`                   | `"a" \\| "b"`               |
  | `anyOf`, `oneOf`, a list of types | `string \\| null`           |
  | `allOf`                           | `{a: string} & {b: number}` |
  | `array` with `items`              | `Array<string>`             |
  | `array` with `prefixItems`        | `[string, number]`          |
  | `object`                          | `{a: string, b?: number}`   |
  | `additionalProperties`            | `{[key: string]: number}`   |
  | `true`, `{}`, anything else       | `unknown`                   |
  | `false`                           | `never`                     |

  Object properties are sorted by name. A property not in `required` gets `?`.

      iex> Pea.Codemode.TypeScript.render(%{
      ...>   "type" => "object",
      ...>   "properties" => %{
      ...>     "mode" => %{"enum" => ["r", "w"]},
      ...>     "lines" => %{"type" => "array", "items" => %{"type" => ["string", "null"]}}
      ...>   }
      ...> })
      ~S'{lines?: Array<string | null>, mode?: "r" | "w"}'

  ## Descriptions

  An object with a described property puts one property on each line. Each
  description is a `//` comment above its property.

      Pea.Codemode.TypeScript.render(%{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string", "description" => "File to read."}},
        "required" => ["path"]
      })
      |> IO.puts()
      # {
      #   // File to read.
      #   path: string,
      # }

  """

  @identifier ~r/^[A-Za-z_$][A-Za-z0-9_$]*$/
  @indent "  "

  @doc """
  Returns the TypeScript type expression for `schema`.

  ## Examples

      iex> Pea.Codemode.TypeScript.render(%{"type" => "string"})
      "string"

      iex> Pea.Codemode.TypeScript.render(%{"type" => ["integer", "null"]})
      "number | null"

  """
  @spec render(map() | boolean()) :: String.t()
  def render(schema), do: type(schema)

  defp type(true), do: "unknown"
  defp type(false), do: "never"
  defp type(%{"const" => value}), do: JSON.encode!(value)

  defp type(%{"enum" => values}) when is_list(values),
    do: union(Enum.map(values, &JSON.encode!/1))

  defp type(%{"anyOf" => variants}) when is_list(variants), do: union(Enum.map(variants, &type/1))
  defp type(%{"oneOf" => variants}) when is_list(variants), do: union(Enum.map(variants, &type/1))

  defp type(%{"allOf" => parts}) when is_list(parts) do
    case parts |> Enum.map(&type/1) |> Enum.reject(&(&1 == "unknown")) do
      [] -> "unknown"
      types -> Enum.map_join(types, " & ", &group/1)
    end
  end

  defp type(%{"type" => types} = schema) when is_list(types),
    do: union(Enum.map(types, &type(%{schema | "type" => &1})))

  defp type(%{"type" => "string"}), do: "string"
  defp type(%{"type" => "number"}), do: "number"
  defp type(%{"type" => "integer"}), do: "number"
  defp type(%{"type" => "boolean"}), do: "boolean"
  defp type(%{"type" => "null"}), do: "null"
  defp type(%{"type" => "array"} = schema), do: array(schema)
  defp type(%{"type" => "object"} = schema), do: object(schema)
  defp type(%{"type" => _}), do: "unknown"

  defp type(schema) when is_map(schema) do
    cond do
      Enum.any?(["properties", "additionalProperties", "required"], &Map.has_key?(schema, &1)) ->
        object(schema)

      Enum.any?(["items", "prefixItems"], &Map.has_key?(schema, &1)) ->
        array(schema)

      true ->
        "unknown"
    end
  end

  defp type(_schema), do: "unknown"

  defp union(types) do
    types = Enum.uniq(types)

    cond do
      "unknown" in types -> "unknown"
      types == [] -> "never"
      true -> Enum.join(types, " | ")
    end
  end

  defp group(type), do: if(String.contains?(type, " | "), do: "(#{type})", else: type)

  defp array(%{"items" => items}) when is_map(items) or is_boolean(items),
    do: "Array<#{type(items)}>"

  defp array(schema) do
    case Map.get(schema, "prefixItems", Map.get(schema, "items")) do
      [_ | _] = items -> "[#{Enum.map_join(items, ", ", &type/1)}]"
      _ -> "Array<unknown>"
    end
  end

  defp object(schema) do
    properties = if is_map(schema["properties"]), do: schema["properties"], else: %{}
    required = if is_list(schema["required"]), do: schema["required"], else: []
    names = properties |> Map.keys() |> Enum.sort()

    members =
      for name <- names do
        optional = if name in required, do: "", else: "?"
        {description(properties[name]), "#{key(name)}#{optional}: #{type(properties[name])}"}
      end

    layout(members ++ index(schema["additionalProperties"], names))
  end

  defp index(nil, []), do: [{nil, "[key: string]: unknown"}]
  defp index(nil, _names), do: []
  defp index(false, _names), do: []
  defp index(additional, _names), do: [{nil, "[key: string]: #{type(additional)}"}]

  defp layout([]), do: "{}"

  defp layout(members) do
    if Enum.all?(members, &match?({nil, _}, &1)) do
      "{#{Enum.map_join(members, ", ", &elem(&1, 1))}}"
    else
      lines = Enum.flat_map(members, fn {text, member} -> comment(text) ++ ["#{member},"] end)
      "{\n" <> Enum.map_join(lines, "\n", &indent/1) <> "\n}"
    end
  end

  defp key(name), do: if(Regex.match?(@identifier, name), do: name, else: JSON.encode!(name))

  defp description(%{"description" => text}) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp description(_property), do: nil

  defp comment(nil), do: []

  defp comment(text) do
    for line <- String.split(text, ~r/\r?\n/),
        line = String.trim(line),
        line != "",
        do: "// #{line}"
  end

  defp indent(line), do: @indent <> String.replace(line, "\n", "\n" <> @indent)
end
