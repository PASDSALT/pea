defmodule Pea.Tool.ArgumentsTest do
  use ExUnit.Case, async: true

  alias Pea.Tool.Arguments

  @schema %{
    "type" => "object",
    "properties" => %{
      "path" => %{"type" => "string", "minLength" => 1},
      "items" => %{"type" => "array", "items" => %{"type" => "string"}},
      "args" => %{"type" => "object", "properties" => %{"n" => %{"type" => "integer"}}}
    },
    "required" => ["path"],
    "additionalProperties" => false
  }

  describe "validate/2" do
    test "returns the arguments when they match" do
      arguments = %{"path" => "a.ex", "items" => ["x"], "args" => %{"n" => 1}}

      assert Arguments.validate(@schema, arguments) == {:ok, arguments}
    end

    test "drops a top-level null and nothing deeper" do
      assert Arguments.validate(@schema, %{"path" => "a.ex", "items" => nil}) ==
               {:ok, %{"path" => "a.ex"}}

      assert {:error, text} =
               Arguments.validate(@schema, %{"path" => "a.ex", "args" => %{"n" => nil}})

      assert text =~ ~s("args/n": value is not of type integer)
    end

    test "names a nested argument by its path" do
      assert Arguments.validate(@schema, %{"path" => "a.ex", "items" => ["x", 2]}) ==
               {:error, ~s(invalid arguments:\n"items/1": value is not of type string)}
    end

    test "reports rejected keys on their containing object" do
      schema = %{"properties" => %{"args" => %{"additionalProperties" => false}}}

      assert Arguments.validate(schema, %{"args" => %{"extra" => 1}}) ==
               {:error,
                ~s(invalid arguments:\n"args": additional properties are not allowed but found property 'extra')}
    end

    test "reports a typed additional property without a duplicate summary" do
      schema = %{"additionalProperties" => %{"type" => "integer"}}

      assert Arguments.validate(schema, %{"count" => "many"}) ==
               {:error, ~s(invalid arguments:\n"count": value is not of type integer)}
    end

    test "lists the problems with the object itself last" do
      assert {:error, text} = Arguments.validate(@schema, %{"extra" => 1, "items" => [3]})

      assert text ==
               """
               invalid arguments:
               "items/0": value is not of type string
               property 'path' is required
               additional properties are not allowed but found property 'extra'\
               """
    end
  end

  describe "build!/1" do
    test "builds a schema once and returns the same root after" do
      schema = %{"type" => "object", "properties" => %{"once" => %{"type" => "string"}}}

      assert Arguments.build!(schema) == Arguments.build!(schema)
      assert :persistent_term.get({Arguments, schema}) == Arguments.build!(schema)
    end

    test "raises for a schema JSV cannot build" do
      assert_raise JSV.BuildError, fn -> Arguments.build!(%{"type" => "whole"}) end
    end
  end
end
