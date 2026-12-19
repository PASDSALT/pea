defmodule Pea.Tool.WriteTest do
  use ExUnit.Case, async: true

  import Pea.Test.Files

  alias Pea.Message
  alias Pea.Tool
  alias Pea.Tool.Context
  alias Pea.Tool.Write

  doctest Pea.Tool.Write

  describe "spec/1" do
    test "names itself and requires both arguments" do
      spec = Write.spec([])

      assert spec.name == "write"
      assert spec.input_schema["required"] == ["path", "content"]
      assert spec.input_schema["properties"]["content"]["type"] == "string"
    end

    # The description is what stops a model restating a 2000-line file to change one
    # line of it, so the pointer at the other tool is load-bearing rather than
    # decorative.
    test "the description points at edit for partial changes" do
      assert Write.spec([]).description =~ "use `edit` instead"
    end
  end

  describe "execution_mode/0" do
    test "writes do not overlap" do
      assert Write.execution_mode() == :sequential
    end
  end

  describe "execute/2, the arguments" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # Not symmetric on purpose: truncating a file is a thing somebody means, and
    # writing to "" is not.
    test "empty content is a request, an empty path is not", %{root: root} do
      assert write(root, "a.txt", "") == {:ok, "write: created #{root}/a.txt (0 bytes)"}
      assert File.read!(Path.join(root, "a.txt")) == ""

      assert refused(root, %{"path" => "", "content" => "x"}) ==
               ~s(write: invalid arguments:\n"path": value length must be at least 1 but is 0)
    end

    test "a non-string argument is refused by name", %{root: root} do
      assert refused(root, %{"path" => "a.txt", "content" => ["x"]}) ==
               ~s(write: invalid arguments:\n"content": value is not of type string)

      assert refused(root, %{"content" => "x"}) ==
               "write: invalid arguments:\nproperty 'path' is required"
    end

    test "both arguments wrong are both reported", %{root: root} do
      assert refused(root, %{"path" => 42, "content" => ["x"]}) ==
               """
               write: invalid arguments:
               "content": value is not of type string
               "path": value is not of type string\
               """
    end

    test "a path outside the root is written", %{root: root} do
      inner = Path.join(root, "inner")

      assert {:ok, _} = write(inner, "../relative.txt", "x")
      assert {:ok, _} = write(inner, Path.join(root, "absolute.txt"), "y")

      assert File.read!(Path.join(root, "relative.txt")) == "x"
      assert File.read!(Path.join(root, "absolute.txt")) == "y"
    end

    test "a refused argument writes nothing", %{root: root} do
      assert {:error, _} = write(root, "a.txt", 42)
      assert File.ls!(root) == []
    end
  end

  describe "execute/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a new file is created and says so", %{root: root} do
      assert write(root, "new.txt", "hello\n") ==
               {:ok, "write: created #{root}/new.txt (6 bytes)"}

      assert File.read!(Path.join(root, "new.txt")) == "hello\n"
    end

    # The distinction the tool exists to report: same call, same arguments, different
    # answer, because the file was there the second time.
    test "the same write twice is created then replaced", %{root: root} do
      assert write(root, "twice.txt", "x") == {:ok, "write: created #{root}/twice.txt (1 bytes)"}
      assert write(root, "twice.txt", "x") == {:ok, "write: replaced #{root}/twice.txt (1 bytes)"}
    end

    test "the byte count is bytes, not characters", %{root: root} do
      assert write(root, "cjk.txt", "日本語") == {:ok, "write: created #{root}/cjk.txt (9 bytes)"}
    end

    test "a directory is refused", %{root: root} do
      assert write(root, ".", "x") ==
               {:error, "write: #{root} is a directory, not a regular file"}
    end

    test "missing parent directories are created", %{root: root} do
      assert write(root, "nope/a.txt", "x") ==
               {:ok, "write: created #{root}/nope/a.txt (1 bytes)"}

      assert File.read!(Path.join(root, "nope/a.txt")) == "x"
    end

    test "existing contents are replaced whole, not overlaid", %{root: root} do
      path = write!(root, "long.txt", String.duplicate("a", 100))

      assert write(root, "long.txt", "b") == {:ok, "write: replaced #{path} (1 bytes)"}
      assert File.read!(path) == "b"
    end
  end

  describe "through Pea.Tool.run/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root, tool_call_id: "call_1")}
    end

    test "a relative path from the model is resolved and written", %{root: root, context: ctx} do
      result = Tool.run(Write, %{"path" => "notes.md", "content" => "# notes\n"}, ctx)

      refute result.error?
      assert result.tool_name == "write"
      assert result.tool_call_id == "call_1"
      assert Message.text(result) == "write: created #{root}/notes.md (8 bytes)"
      assert File.read!(Path.join(root, "notes.md")) == "# notes\n"
    end

    test "a file in a missing directory is created with its parents", %{context: context} do
      result = Tool.run(Write, %{"path" => "lib/new/a.ex", "content" => "x"}, context)

      refute result.error?
      assert Message.text(result) =~ "created #{context.root}/lib/new/a.ex"
    end

    # Round trip, because the two tools have to agree about the bytes: what `write`
    # put down is what `read` hands back, and the containment rule is the same one.
    test "what write wrote, read reads", %{context: context} do
      contents = "defmodule A do\n  def a, do: :ok\nend\n"

      assert %{error?: false} =
               Tool.run(Write, %{"path" => "a.ex", "content" => contents}, context)

      result = Tool.run(Pea.Tool.Read, %{"path" => "a.ex"}, context)

      refute result.error?
      assert Message.text(result) == contents
    end
  end

  defp refused(root, arguments) do
    result = Tool.run(Write, arguments, Context.new(root: root, tool_call_id: "c1"))
    assert result.error?
    Message.text(result)
  end

  defp write(root, path, content) do
    Write.execute(%{"path" => path, "content" => content}, Context.new(root: root))
  end
end
