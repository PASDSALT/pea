defmodule Pea.Shell.OutputTest do
  use ExUnit.Case, async: true

  alias Pea.Shell.Output

  doctest Pea.Shell.Output

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(Path.expand(tmp_dir), "out.log")}
  end

  test "output under the cap is kept whole, with no file", %{path: path} do
    result = run(["one\n", "two\n"], path: path)

    assert result.output == "one\ntwo\n"
    refute result.truncated?
    refute result.spilled?
    refute File.exists?(path)
  end

  test "the tail is kept and starts at a line", %{path: path} do
    result = run(["line1\n", "line2\n", "line3\n"], path: path, max_bytes: 8)

    assert result.output == "line3\n"
    assert Output.render(result) =~ "showing the last 6 of 18 bytes"
  end

  test "the file holds everything, from the first read", %{path: path} do
    result = run(["line1\n", "line2\n", "line3\n"], path: path, max_bytes: 8)

    assert File.read!(path) == "line1\nline2\nline3\n"
    assert Output.render(result) =~ "the whole of the output is in #{path}"
  end

  test "the file stops at its cap and keeps the head", %{path: path} do
    reads = for i <- 1..10, do: "line#{i}\n"
    result = run(reads, path: path, max_bytes: 8, max_file_bytes: 20)

    assert File.read!(path) == "line1\nline2\nline3\nli"
    assert Output.render(result) =~ "the first 20 of 61 bytes of the output are in #{path}"
  end

  test "a character cut by the cap is dropped", %{path: path} do
    result = run(["日日日"], path: path, max_bytes: 4)

    assert result.output == "日"
    assert result.replaced == 0
  end

  test "invalid bytes are replaced and counted", %{path: path} do
    result = run([<<"a", 0x80, "b">>], path: path)

    assert result.output == "a�b"
    assert Output.render(result) =~ "1 byte(s) of output were not valid UTF-8"
  end

  test "path/3 names the file after the call" do
    assert Output.path("/logs", "s 1", "c1") == "/logs/bash-s_1-c1.log"
    assert Output.path(nil, "s1", "c1") == "/tmp/pea/bash-s1-c1.log"
  end

  defp run(reads, opts) do
    reads
    |> Enum.reduce(Output.new(opts), &Output.keep(&2, &1))
    |> Output.result()
  end
end
