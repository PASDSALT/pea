defmodule Pea.Test.Files do
  @moduledoc """
  The two things every file-tool test does to a `tmp_dir`.

  `Pea.Tool.Read`, `Pea.Tool.Write`, `Pea.Tool.Edit` and `Pea.Tool.FS` each need
  to put a file somewhere and get its path back, and two of them need a file's
  permission bits without the type bits `File.stat/2` reports. Both were copied per
  suite; one copy, imported, so a fifth file tool's tests do not make a fifth.
  """

  import Bitwise, only: [&&&: 2]

  @doc """
  Writes `contents` to `name` under `root` and returns the path it wrote.

  Returning the path is the whole point — a test that has just made a fixture almost
  always names it again on the next line.
  """
  @spec write!(Path.t(), Path.t(), iodata()) :: Path.t()
  def write!(root, name, contents) do
    path = Path.join(root, name)
    File.write!(path, contents)

    path
  end

  @doc """
  A file's permission bits, without the type bits.

  `File.stat/2`'s `mode` carries the file type in its high bits, so a regular `0o644`
  file reports `0o100644` and a bare comparison against `0o644` fails. Masking to the
  low twelve keeps setuid, setgid and sticky, which is the range `Pea.Tool.FS`
  preserves across a write and therefore the range worth asserting on.
  """
  @spec mode(Path.t()) :: non_neg_integer()
  def mode(path), do: File.stat!(path).mode &&& 0o7777
end
