defmodule Pea.Tool.FSTest do
  use ExUnit.Case, async: true

  import Pea.Test.Files

  alias Pea.Tool.Context
  alias Pea.Tool.FS

  @env Pea.Env.Local.env("/")

  doctest Pea.Tool.FS

  describe "write/3" do
    @describetag :tmp_dir

    test "a new file is created", %{tmp_dir: dir} do
      path = Path.join(dir, "new.txt")

      assert FS.write(@env, path, "hello\n") == {:ok, :created}
      assert File.read!(path) == "hello\n"
    end

    test "an existing file is replaced, not appended to", %{tmp_dir: dir} do
      path = Path.join(dir, "old.txt")
      File.write!(path, "the whole previous contents\n")

      assert FS.write(@env, path, "new\n") == {:ok, :replaced}
      assert File.read!(path) == "new\n"
    end

    test "iodata is written as one file", %{tmp_dir: dir} do
      path = Path.join(dir, "iodata.txt")

      assert FS.write(@env, path, ["one", "-", ["two", "-three"]]) ==
               {:ok, :created}

      assert File.read!(path) == "one-two-three"
    end

    test "empty contents truncate the file", %{tmp_dir: dir} do
      path = Path.join(dir, "truncate.txt")
      File.write!(path, "gone\n")

      assert FS.write(@env, path, "") == {:ok, :replaced}
      assert File.read!(path) == ""
    end

    # The finding this function exists for. A rename carries the *temp* file's
    # permissions, so the naive version silently turns an executable script into a
    # non-executable one — measured at 0755 in and 0644 out before the chmod was
    # added. Nothing about the write reports it, and the next run of the script is
    # the failure.
    test "the target's mode survives the rename", %{tmp_dir: dir} do
      path = Path.join(dir, "script.sh")
      File.write!(path, "#!/bin/sh\necho old\n")
      File.chmod!(path, 0o755)

      assert FS.write(@env, path, "#!/bin/sh\necho new\n") == {:ok, :replaced}
      assert mode(path) == 0o755
    end

    test "a restrictive mode survives too, and is not widened", %{tmp_dir: dir} do
      path = Path.join(dir, "secret.txt")
      File.write!(path, "old\n")
      File.chmod!(path, 0o600)

      assert FS.write(@env, path, "new\n") == {:ok, :replaced}
      assert mode(path) == 0o600
    end

    # A new file has no mode to copy, so it gets what the umask gives — which is what
    # File.write/2 would have given it. Asserted against a file written the ordinary
    # way rather than against a literal, since the umask is the host's business.
    test "a new file gets the same mode File.write/2 would have given it", %{tmp_dir: dir} do
      ours = Path.join(dir, "ours.txt")
      theirs = Path.join(dir, "theirs.txt")

      assert FS.write(@env, ours, "x") == {:ok, :created}
      File.write!(theirs, "x")

      assert mode(ours) == mode(theirs)
    end

    test "no temp file is left behind", %{tmp_dir: dir} do
      assert FS.write(@env, Path.join(dir, "a.txt"), "a") == {:ok, :created}
      assert FS.write(@env, Path.join(dir, "a.txt"), "b") == {:ok, :replaced}

      assert File.ls!(dir) == ["a.txt"]
    end

    # The temp file's name carries no part of the target's, which is what keeps a
    # 250-byte filename writable: the obvious basename-plus-suffix scheme is
    # :enametoolong here, so `write` would fail on a file `read` handles fine.
    test "a filename at the length limit is writable", %{tmp_dir: dir} do
      path = Path.join(dir, String.duplicate("n", 250))

      assert FS.write(@env, path, "x") == {:ok, :created}
      assert File.read!(path) == "x"
    end

    test "a directory is refused rather than renamed over", %{tmp_dir: dir} do
      path = Path.join(dir, "adir")
      File.mkdir_p!(path)

      assert FS.write(@env, path, "x") == {:error, {:not_a_file, path, :directory}}
      assert File.dir?(path)
    end

    # Pea.Session.Recorder's rule, for its reason: an implicit mkdir_p turns one
    # mistyped path into a tree of directories nobody asked for.
    test "missing parent directories are created", %{tmp_dir: dir} do
      path = Path.join([dir, "nope", "deep", "a.txt"])

      assert FS.write(@env, path, "x") == {:ok, :created}
      assert File.read!(path) == "x"
    end

    test "an unwritable directory reports the posix reason", %{tmp_dir: dir} do
      locked = Path.join(dir, "locked")
      File.mkdir_p!(locked)
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      path = Path.join(locked, "a.txt")

      assert FS.write(@env, path, "x") == {:error, {:unwritable, path, :eacces}}
    end

    # Two facts in one test, because they are the same fact from both ends: the mode
    # comes from the link's *target* (File.stat/2 follows links) and the rename lands
    # on the *link* (rename/2 does not). The second is why a symlink out of the root
    # cannot be written through — half of the hole Pea.Tool.Context documents.
    test "a symlink is replaced rather than written through", %{tmp_dir: dir} do
      target = Path.join(dir, "outside.txt")
      link = Path.join(dir, "inside.txt")
      File.write!(target, "untouched\n")
      File.chmod!(target, 0o640)
      File.ln_s!(target, link)

      assert FS.write(@env, link, "new\n") == {:ok, :replaced}

      assert File.read!(target) == "untouched\n"
      assert File.read!(link) == "new\n"
      assert File.lstat!(link).type == :regular
      assert mode(link) == 0o640
    end

    test "a dangling symlink is a create, and the link goes", %{tmp_dir: dir} do
      link = Path.join(dir, "dangling.txt")
      File.ln_s!(Path.join(dir, "gone.txt"), link)

      assert FS.write(@env, link, "new\n") == {:ok, :created}
      assert File.lstat!(link).type == :regular
      refute File.exists?(Path.join(dir, "gone.txt"))
    end

    # The mechanism the atomicity rests on: the bytes go to a *different* file and the
    # name is moved onto them, so the name is never bound to a partial file. Pinned
    # through an open handle and the inode rather than by racing a reader against a
    # writer — a 64 MB in-place `File.write/2` was probed and never caught mid-flight,
    # because only two or three reads overlap a write of any size. So the concurrent
    # property is not observable at test scale, and this is the thing that produces it.
    # Replacing the temp-and-rename with an in-place write fails both assertions.
    test "the contents are written to a new file and the name moved onto it", %{tmp_dir: dir} do
      path = Path.join(dir, "swap.txt")
      File.write!(path, "old\n")
      before = File.stat!(path).inode

      {:ok, fd} = File.open(path, [:read, :binary, :raw])

      assert FS.write(@env, path, "new\n") == {:ok, :replaced}

      assert :file.pread(fd, 0, 4) == {:ok, "old\n"}
      assert :ok = File.close(fd)

      assert File.read!(path) == "new\n"
      assert File.stat!(path).inode != before
    end
  end

  describe "resolve/2" do
    test "expands against the root" do
      context = Context.new(root: "/app")

      assert FS.resolve("lib/a.ex", context) == "/app/lib/a.ex"
      assert FS.resolve("/etc/hosts", context) == "/etc/hosts"
      assert FS.resolve("../x", context) == "/x"
    end
  end

  describe "describe/1" do
    test "every reason renders as a sentence naming the path" do
      assert FS.describe({:not_a_file, "/app/lib", :directory}) ==
               "/app/lib is a directory, not a regular file"

      assert FS.describe({:binary_file, "/app/a.png", 5}) ==
               "/app/a.png is 5 bytes of binary data, not text"

      assert FS.describe({:unwritable, "/app/a.ex", :eacces}) ==
               "/app/a.ex could not be written: permission denied"
    end

    # No catch-all: inspecting an unknown reason at a model is how a struct dump ends
    # up in a conversation looking like an answer.
    test "an unknown reason raises rather than being inspected" do
      # Assembled at runtime because the compiler knows describe/1's clauses and warns
      # on a literal it cannot match. The situation being pinned is a *later* reason
      # added to the type without a sentence to go with it.
      unknown = List.to_tuple([:invented, "/app/a.ex"])

      assert_raise FunctionClauseError, fn -> FS.describe(unknown) end
    end
  end
end
