defmodule Pea.Tool.EnvFilesTest do
  use ExUnit.Case, async: true

  alias Pea.Test.Env, as: TestEnv
  alias Pea.Tool.{Context, Edit, Read, Write}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    root = Path.expand(tmp_dir)
    context = Context.new(root: root, env: TestEnv.new(root, test: self()))
    {:ok, root: root, context: context}
  end

  test "write, read and edit go through the context's env", %{root: root, context: context} do
    path = Path.join(root, "a.txt")

    assert {:ok, _} = Write.execute(%{"path" => "a.txt", "content" => "one two"}, context)
    assert_received {:env_write, ^path}

    assert Read.execute(%{"path" => "a.txt"}, context) == {:ok, "one two"}
    assert_received {:env_stat, ^path}
    assert_received {:env_read, ^path, _max_bytes}

    assert {:ok, _} =
             Edit.execute(
               %{"path" => "a.txt", "old_string" => "two", "new_string" => "2"},
               context
             )

    assert_received {:env_write, ^path}
    assert File.read!(path) == "one 2"
  end
end
