defmodule Pea.Tool.EditTest do
  use ExUnit.Case, async: true

  import Pea.Test.Files

  alias Pea.Message
  alias Pea.Tool
  alias Pea.Tool.Context
  alias Pea.Tool.Edit

  doctest Pea.Tool.Edit

  describe "spec/1" do
    test "names itself and requires all three arguments" do
      spec = Edit.spec([])

      assert spec.name == "edit"
      assert spec.input_schema["required"] == ["path", "old_string", "new_string"]
    end

    # The uniqueness rule is only a safety property if the model knows the rule before
    # it calls, and knows what to do about a refusal. Both are in the description
    # because a model does not read this module's docs.
    test "the description states the uniqueness rule and the fix for breaking it" do
      description = Edit.spec([]).description

      assert description =~ "exactly once"
      assert description =~ "more of the surrounding lines"
    end
  end

  describe "execution_mode/0" do
    test "edits do not overlap" do
      assert Edit.execution_mode() == :sequential
    end
  end

  describe "execute/2, the arguments" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root)}
    end

    # Two reasons that agree, and the second is why this is a *check* rather than a
    # matter of taste: an empty pattern matches at every offset, so uniqueness is
    # meaningless — and :binary.match/3 raises ArgumentError on one, so without the
    # schema's minLength the model's empty argument would be a crash.
    test "an empty old_string is refused before it can raise", ctx do
      write!(ctx.root, "a.ex", "anything\n")

      assert refused(ctx, %{"path" => "a.ex", "old_string" => "", "new_string" => "b"}) ==
               ~s(edit: invalid arguments:\n"old_string": value length must be at least 1 but is 0)

      assert_raise ArgumentError, fn -> :binary.match("abc", "") end
    end

    test "identical strings are refused as a no-op", ctx do
      write!(ctx.root, "a.ex", "same\n")

      assert edit(ctx, "a.ex", "same", "same") ==
               {:error,
                ~s(edit: "old_string" and "new_string" are identical, so there is nothing to change in #{ctx.root}/a.ex)}
    end

    test "a non-string argument is refused by name", ctx do
      assert refused(ctx, %{"path" => "a.ex", "old_string" => 42, "new_string" => "b"}) ==
               ~s(edit: invalid arguments:\n"old_string": value is not of type string)

      assert refused(ctx, %{"path" => "a.ex", "old_string" => "a"}) ==
               "edit: invalid arguments:\nproperty 'new_string' is required"
    end

    test "a path outside the root is edited", ctx do
      path = write!(ctx.root, "outside.ex", "one two")
      inner = %{ctx | context: Context.new(root: Path.join(ctx.root, "inner"))}

      assert {:ok, _} = edit(inner, "../outside.ex", "one", "1")
      assert {:ok, _} = edit(inner, path, "two", "2")

      assert File.read!(path) == "1 2"
    end
  end

  describe "execute/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root)}
    end

    test "the one occurrence is replaced and the rest of the file is untouched", ctx do
      path = write!(ctx.root, "a.ex", "one\ntwo\nthree\n")

      assert edit(ctx, "a.ex", "two", "TWO") ==
               {:ok, "edit: replaced 1 occurrence in #{path} at line 2 (14 bytes)"}

      assert File.read!(path) == "one\nTWO\nthree\n"
    end

    test "an empty new_string deletes the text", ctx do
      path = write!(ctx.root, "a.ex", "keep\nremove me\nkeep\n")

      assert {:ok, _} = edit(ctx, "a.ex", "remove me\n", "")
      assert File.read!(path) == "keep\nkeep\n"
    end

    # The line number is the one thing the model does not already know, and it is what
    # lets it check its own work.
    test "the line reported is the line the match starts on", ctx do
      write!(ctx.root, "a.ex", "1\n2\n3\n4\ntarget\n6\n")

      assert {:ok, text} = edit(ctx, "a.ex", "target", "hit")
      assert text =~ " at line 5 "
    end

    test "a match at the very start of the file is line 1", ctx do
      write!(ctx.root, "a.ex", "first\nsecond\n")

      assert {:ok, text} = edit(ctx, "a.ex", "first", "1st")
      assert text =~ " at line 1 "
    end

    # A multi-line old_string is reported at the line it *starts* on, which is the
    # line the model can find in its own read of the file.
    test "a multi-line match is reported at its first line", ctx do
      path = write!(ctx.root, "a.ex", "a\nb\nstart\nmiddle\nend\nz\n")

      assert {:ok, text} = edit(ctx, "a.ex", "start\nmiddle\nend", "one")
      assert text =~ " at line 3 "
      assert File.read!(path) == "a\nb\none\nz\n"
    end

    # Each refusal has to name the fix, because the model's next move differs: not
    # found means look again, not unique means say more.
    test "text that is not there is a refusal, and the file is unchanged", ctx do
      path = write!(ctx.root, "a.ex", "one\ntwo\n")

      assert {:error, text} = edit(ctx, "a.ex", "three", "THREE")
      assert text =~ ~s(edit: #{path} does not contain the text in "old_string")
      assert text =~ "may differ in whitespace, indentation or line endings"
      assert File.read!(path) == "one\ntwo\n"
    end

    # Two things are asserted, and the second is the point: the count reaches the
    # model, *and* nothing was edited. A tool that changed the first of four and then
    # complained would be worse than one that did nothing.
    test "text appearing more than once is refused, with the count", ctx do
      path = write!(ctx.root, "a.ex", "def run(x) do\n:a\nend\ndef run(x) do\n:b\nend\n")

      assert edit(ctx, "a.ex", "def run(x) do", "def run(y) do") ==
               {:error,
                ~s(edit: the text in "old_string" appears 2 times in #{path}; ) <>
                  "include enough surrounding lines to name just one"}

      assert File.read!(path) == "def run(x) do\n:a\nend\ndef run(x) do\n:b\nend\n"
    end

    test "the count is every occurrence, not just the first two", ctx do
      write!(ctx.root, "a.ex", String.duplicate("x\n", 7))

      assert {:error, text} = edit(ctx, "a.ex", "x", "y")
      assert text =~ "appears 7 times"
    end

    # The overlap finding. :binary.matches/2 resumes past the end of each match, so it
    # reports one match for "\n\n" here and the edit would land on the first of two
    # equally good offsets while claiming the text was unique. Counting offsets makes
    # it the refusal it should be.
    test "a pattern overlapping itself is counted once per offset", ctx do
      write!(ctx.root, "a.ex", "\n\n\n")

      assert length(:binary.matches("\n\n\n", "\n\n")) == 1

      assert {:error, text} = edit(ctx, "a.ex", "\n\n", "\n")
      assert text =~ "appears 2 times"
    end

    test "an overlapping pattern occurring genuinely once still edits", ctx do
      path = write!(ctx.root, "a.ex", "abab\n")

      assert {:ok, _} = edit(ctx, "a.ex", "abab", "ab")
      assert File.read!(path) == "ab\n"
    end

    # Byte-exact, so a CRLF file does not contain an LF-spelled old_string. Told it was
    # not found, rather than having the request reinterpreted into a rewrite of every
    # line ending in the file.
    test "line endings are not normalised", ctx do
      path = write!(ctx.root, "crlf.txt", "one\r\ntwo\r\n")

      assert {:error, text} = edit(ctx, "crlf.txt", "one\ntwo", "x")
      assert text =~ "does not contain the text"

      assert {:ok, _} = edit(ctx, "crlf.txt", "one\r\ntwo", "x")
      assert File.read!(path) == "x\r\n"
    end

    # The likeliest way for a model to get this wrong: retyping a block of code and
    # losing its indentation. Refused, rather than matched loosely and reindented to
    # something nobody wrote.
    test "indentation is part of the match", ctx do
      path = write!(ctx.root, "a.ex", "def a do\n  :ok\nend\n")

      assert {:error, text} = edit(ctx, "a.ex", "def a do\n:ok\nend", "x")
      assert text =~ "does not contain the text"

      assert {:ok, _} = edit(ctx, "a.ex", "def a do\n  :ok\nend", "x")
      assert File.read!(path) == "x\n"
    end

    test "a missing file is a sentence naming the path", ctx do
      assert edit(ctx, "nope.ex", "a", "b") ==
               {:error, "edit: #{ctx.root}/nope.ex: no such file or directory"}
    end

    test "a directory is not a regular file", ctx do
      assert edit(ctx, ".", "a", "b") ==
               {:error, "edit: #{ctx.root} is a directory, not a regular file"}
    end

    # A model cannot have read these bytes — `read` refuses them — so it cannot know
    # what it is asking to replace.
    test "a binary file is refused, naming its size", ctx do
      path = write!(ctx.root, "a.png", <<0xFF, 0xD8, 0xFF, 0xE0, 0x00>>)

      assert edit(ctx, "a.png", "a", "b") ==
               {:error, "edit: #{path} is 5 bytes of binary data, not text"}
    end

    # Refused rather than truncated, because writing back a prefix would delete the
    # rest of the file — which is what this cap means and Pea.Tool.Read's does not,
    # under the same option name.
    test "a file over the limit is refused by size", ctx do
      path = write!(ctx.root, "big.log", String.duplicate("a", 200))

      assert edit(ctx, "big.log", "a", "b", max_bytes: 100) ==
               {:error, "edit: #{path} is 200 bytes, over the 100-byte limit for one edit"}
    end

    test "a file exactly at the limit is edited", ctx do
      write!(ctx.root, "exact.txt", String.duplicate("a", 100) <> "z")

      assert {:ok, _} = edit(ctx, "exact.txt", "z", "Z", max_bytes: 101)
    end

    test "the default limit is 1 MiB, and a file under it is edited", ctx do
      write!(ctx.root, "under.txt", String.duplicate("a", 1_048_576 - 1) <> "z")
      over = write!(ctx.root, "over.txt", String.duplicate("a", 1_048_576) <> "z")

      assert {:ok, _} = edit(ctx, "under.txt", "z", "Z")

      assert edit(ctx, "over.txt", "z", "Z") ==
               {:error,
                "edit: #{over} is 1048577 bytes, over the 1048576-byte limit for one edit"}
    end

    # The write goes through Pea.Tool.FS.write/2, so an edit inherits its atomicity
    # and its mode handling — asserted here rather than assumed, since an edited
    # script losing its executable bit is exactly as broken as a written one.
    test "an edited file keeps its mode", ctx do
      path = write!(ctx.root, "run.sh", "#!/bin/sh\necho old\n")
      File.chmod!(path, 0o755)

      assert {:ok, _} = edit(ctx, "run.sh", "old", "new")
      assert mode(path) == 0o755
    end

    test "no temp file is left behind", ctx do
      write!(ctx.root, "a.ex", "one\n")

      assert {:ok, _} = edit(ctx, "a.ex", "one", "two")
      assert File.ls!(ctx.root) == ["a.ex"]
    end
  end

  describe "through Pea.Tool.run/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root, tool_call_id: "call_1")}
    end

    test "an edit from the model lands and is reported", ctx do
      write!(ctx.root, "a.ex", "def a, do: :ok\n")

      arguments = %{"path" => "a.ex", "old_string" => ":ok", "new_string" => ":fine"}
      result = Tool.run(Edit, arguments, ctx.context)

      refute result.error?
      assert result.tool_name == "edit"
      assert result.tool_call_id == "call_1"

      assert Message.text(result) ==
               "edit: replaced 1 occurrence in #{ctx.root}/a.ex at line 1 (17 bytes)"

      assert File.read!(Path.join(ctx.root, "a.ex")) == "def a, do: :fine\n"
    end

    # The whole contract, from the model's side: it asked, it was refused, and what it
    # was told is enough to get it right next turn without reading the file again.
    test "a non-unique match comes back as an error result the model can act on", ctx do
      write!(ctx.root, "a.ex", "x = 1\ny = 2\nx = 1\n")

      arguments = %{"path" => "a.ex", "old_string" => "x = 1", "new_string" => "x = 3"}
      result = Tool.run(Edit, arguments, ctx.context)

      assert result.error?

      assert Message.text(result) ==
               "edit: the text in \"old_string\" appears 2 times in #{ctx.root}/a.ex;" <>
                 " include enough surrounding lines to name just one"

      assert File.read!(Path.join(ctx.root, "a.ex")) == "x = 1\ny = 2\nx = 1\n"
    end

    test "the disambiguating retry succeeds", ctx do
      write!(ctx.root, "a.ex", "x = 1\ny = 2\nx = 1\n")

      arguments = %{
        "path" => "a.ex",
        "old_string" => "y = 2\nx = 1",
        "new_string" => "y = 2\nx = 3"
      }

      result = Tool.run(Edit, arguments, ctx.context)

      refute result.error?
      assert File.read!(Path.join(ctx.root, "a.ex")) == "x = 1\ny = 2\nx = 3\n"
    end

    test "an empty old_string is an error result rather than a crash", ctx do
      write!(ctx.root, "a.ex", "anything\n")

      arguments = %{"path" => "a.ex", "old_string" => "", "new_string" => "x"}
      result = Tool.run(Edit, arguments, ctx.context)

      assert result.error?

      assert Message.text(result) ==
               ~s(edit: invalid arguments:\n"old_string": value length must be at least 1 but is 0)
    end
  end

  defp refused(ctx, arguments) do
    result = Tool.run(Edit, arguments, %{ctx.context | tool_call_id: "c1"})
    assert result.error?
    Message.text(result)
  end

  defp edit(ctx, path, old, new, opts \\ []) do
    arguments = %{"path" => path, "old_string" => old, "new_string" => new}

    Edit.execute(arguments, %{ctx.context | opts: opts})
  end
end
