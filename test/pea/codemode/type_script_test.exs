defmodule Pea.Codemode.TypeScriptTest do
  use ExUnit.Case, async: true

  alias Pea.Codemode.TypeScript
  alias Pea.Tool.Bash
  alias Pea.Tool.Read

  doctest TypeScript

  defp object(properties, required \\ []),
    do: %{"type" => "object", "properties" => properties, "required" => required}

  describe "render/1" do
    test "scalars" do
      assert TypeScript.render(%{"type" => "number"}) == "number"
      assert TypeScript.render(%{"type" => "integer"}) == "number"
      assert TypeScript.render(%{"type" => "boolean"}) == "boolean"
      assert TypeScript.render(%{"type" => "null"}) == "null"
      assert TypeScript.render(%{"type" => "bogus"}) == "unknown"
      assert TypeScript.render(%{}) == "unknown"
      assert TypeScript.render(true) == "unknown"
      assert TypeScript.render(false) == "never"
    end

    test "const and enum" do
      assert TypeScript.render(%{"const" => 1}) == "1"
      assert TypeScript.render(%{"const" => "a\"b"}) == ~S("a\"b")
      assert TypeScript.render(%{"enum" => ["a", 1, nil, "a"]}) == ~S("a" | 1 | null)
      assert TypeScript.render(%{"enum" => []}) == "never"
    end

    test "unions and intersections" do
      assert TypeScript.render(%{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}) ==
               "string | null"

      assert TypeScript.render(%{"oneOf" => [%{"type" => "string"}, true]}) == "unknown"

      assert TypeScript.render(%{
               "allOf" => [
                 object(%{"a" => %{"type" => "string"}}),
                 %{"enum" => ["x", "y"]},
                 %{}
               ]
             }) == ~S[{a?: string} & ("x" | "y")]

      assert TypeScript.render(%{"allOf" => [%{}]}) == "unknown"
    end

    test "a list of types keeps the rest of the schema" do
      schema = %{"type" => ["array", "null"], "items" => %{"type" => "string"}}
      assert TypeScript.render(schema) == "Array<string> | null"
    end

    test "arrays" do
      assert TypeScript.render(%{"type" => "array"}) == "Array<unknown>"
      assert TypeScript.render(%{"items" => %{"type" => "number"}}) == "Array<number>"

      assert TypeScript.render(%{
               "type" => "array",
               "prefixItems" => [%{"type" => "string"}, %{"type" => "number"}]
             }) == "[string, number]"

      assert TypeScript.render(%{"type" => "array", "items" => [%{"type" => "boolean"}]}) ==
               "[boolean]"
    end

    test "objects" do
      assert TypeScript.render(%{"type" => "object"}) == "{[key: string]: unknown}"

      assert TypeScript.render(%{"type" => "object", "additionalProperties" => false}) == "{}"

      assert TypeScript.render(%{
               "type" => "object",
               "additionalProperties" => %{"type" => "number"}
             }) == "{[key: string]: number}"

      assert TypeScript.render(%{
               "properties" => %{"a" => %{"type" => "string"}},
               "additionalProperties" => true
             }) == "{a?: string, [key: string]: unknown}"

      assert TypeScript.render(object(%{"b" => %{}, "a-b" => %{"type" => "string"}}, ["a-b"])) ==
               ~S|{"a-b": string, b?: unknown}|
    end

    test "a described property puts each property on its own line" do
      schema =
        object(
          %{
            "path" => %{"type" => "string", "description" => " Where.\nRelative or absolute. "},
            "opts" => object(%{"deep" => %{"type" => "boolean", "description" => "Recurse."}}),
            "limit" => %{"type" => "integer", "description" => "  "}
          },
          ["path"]
        )

      assert TypeScript.render(schema) == """
             {
               limit?: number,
               opts?: {
                 // Recurse.
                 deep?: boolean,
               },
               // Where.
               // Relative or absolute.
               path: string,
             }\
             """
    end

    test "Bash and Read output schemas" do
      bash = Bash.spec([]).output_schema
      read = Read.spec([]).output_schema

      assert TypeScript.render(bash) ==
               "{exit_code: number, full_output_path: string | null, output: string, truncated: boolean}"

      assert TypeScript.render(read) == "{content: string, size: number, truncated: boolean}"
    end
  end
end
