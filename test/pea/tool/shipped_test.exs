defmodule Pea.Tool.ShippedTest do
  use ExUnit.Case, async: true

  alias Pea.API.Context
  alias Pea.API.ToolDecl
  alias Pea.Tool.Agent
  alias Pea.Tool.Bash
  alias Pea.Tool.Edit
  alias Pea.Tool.ListTasks
  alias Pea.Tool.ManageTask
  alias Pea.Tool.Read
  alias Pea.Tool.Write

  # The tools this build ships, written out here rather than read from the library,
  # because there is nowhere in the library that lists them any more: a session's
  # tools are whatever list its host wrote. So this attribute is a fifth tool's only
  # reminder to come back — every test below is driven off it, and none of them
  # restates what it checks.
  @shipped [Read, Write, Edit, Bash, ManageTask, ListTasks, Agent]

  describe "conformance" do
    # The declaration is what makes a missing callback a compile warning, so it is the
    # one thing to assert: the compiler covers the callbacks themselves.
    test "every shipped module declares the behaviour" do
      for tool <- @shipped do
        Code.ensure_loaded!(tool)

        assert Pea.Tool in (tool.module_info(:attributes)[:behaviour] || [])
      end
    end

    # A schema that does not accept an empty list has a required option, and a tool
    # that must be configured to run is not one of these. The defaults it fills in
    # are the ones each module's own attributes hold, which is what its docs show.
    test "options/0 is a schema that accepts no options at all" do
      for tool <- @shipped do
        assert {:ok, _defaults} = NimbleOptions.validate([], tool.options())
      end

      assert Enum.sort(NimbleOptions.validate!([], Read.options())) == [
               codemode_max_bytes: 1_048_576,
               max_bytes: 65_536,
               max_image_bytes: 3_750_000,
               max_range_file_bytes: 10_485_760
             ]

      assert NimbleOptions.validate!([], Edit.options()) == [max_bytes: 1_048_576]
      assert NimbleOptions.validate!([], Write.options()) == []

      assert Enum.sort(NimbleOptions.validate!([], Bash.options())) == [
               codemode_max_output_bytes: 1_048_576,
               max_file_bytes: 67_108_864,
               max_output_bytes: 65_536,
               progress_interval: 100,
               timeout: 120_000
             ]

      assert NimbleOptions.validate!([], ManageTask.options()) == [timeout: 30_000]
      assert NimbleOptions.validate!([], ListTasks.options()) == []
      assert NimbleOptions.validate!([], Agent.options()) == [types: %{"default" => []}]
    end

    test "execution_mode/0 is one of the two the runner knows" do
      for tool <- @shipped do
        assert tool.execution_mode() in [:parallel, :sequential]
      end
    end

    # What a session refuses across its own `:tools`, asserted of the seven that ship
    # together — because they are the list most hosts start from, and two of them
    # colliding would make one unreachable in every one of those sessions.
    test "no two of them claim one name" do
      names = Enum.map(@shipped, &Pea.Tool.name/1)

      assert Enum.uniq(names) == names
    end
  end

  describe "declarations" do
    test "spec/1 returns a declaration per tool" do
      specs = Enum.map(@shipped, &Pea.Tool.spec/1)

      assert length(specs) == length(@shipped)
      assert Enum.all?(specs, &is_struct(&1, ToolDecl))
    end

    # A schema is wire-shaped: it goes to the provider untouched. An atom key or a
    # tuple in there is a raise at request time, on the one code path that only runs
    # when a model has been told the tool exists.
    test "every schema is JSON-encodable, with string keys" do
      for tool <- @shipped do
        %ToolDecl{name: name, input_schema: schema} = Pea.Tool.spec(tool)

        assert Enum.all?(Map.keys(schema), &is_binary/1), "#{name} has a non-string schema key"
        assert is_binary(JSON.encode!(schema))
      end
    end

    test "the declarations are what Pea.API.Context takes" do
      specs = Enum.map(@shipped, &Pea.Tool.spec/1)

      assert Context.new(tools: specs).tools == specs
    end
  end
end
