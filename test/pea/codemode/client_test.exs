defmodule Pea.Codemode.ClientTest do
  use ExUnit.Case, async: true

  alias Pea.Codemode.Client

  @moduletag :tmp_dir

  @init_ok ~s({"ok":{"protocol":1,"engine":"fake 1"}})

  defmodule FakeRuntime do
    # Runs test/fixtures/codemode/fake_runtime.sh with a log path and its actions.
    @behaviour Pea.Codemode.Runtime

    @script Path.expand("../../fixtures/codemode/fake_runtime.sh", __DIR__)

    @impl true
    def command(opts) do
      if pid = opts[:notify], do: send(pid, {:command, opts})

      case Keyword.fetch(opts, :error) do
        {:ok, text} -> {:error, text}
        :error -> {:ok, {@script, [Keyword.fetch!(opts, :log) | Keyword.fetch!(opts, :actions)]}}
      end
    end
  end

  defmodule MissingRuntime do
    @behaviour Pea.Codemode.Runtime

    @impl true
    def command(_opts), do: {:ok, {"/nonexistent/codemode-runtime", []}}
  end

  describe "start/2" do
    test "sends init with the prelude and default limits", %{tmp_dir: dir} do
      assert {:ok, %Client{engine: "fake 1"}} = start(dir, [@init_ok])

      assert [%{"init" => init}] = requests(dir)
      assert init["prelude"] == File.read!("priv/codemode/prelude.js")
      assert init["timeout_ms"] == 1_000
      assert init["memory_mb"] == 64
    end

    test "sends the prelude and limits it's given", %{tmp_dir: dir} do
      opts = [prelude: "({})", timeout_ms: 50, memory_mb: 8]
      assert {:ok, %Client{timeout_ms: 50}} = start(dir, [@init_ok], opts)

      assert [%{"init" => %{"prelude" => "({})", "timeout_ms" => 50, "memory_mb" => 8}}] =
               requests(dir)
    end

    test "passes the limits to command/1", %{tmp_dir: dir} do
      runtime = {FakeRuntime, log: log(dir), actions: [@init_ok], notify: self()}
      assert {:ok, _client} = Client.start(runtime, timeout_ms: 50, memory_mb: 8)

      assert_received {:command, opts}
      assert opts[:timeout_ms] == 50
      assert opts[:memory_mb] == 8
    end

    test "returns the codemode runtime's command error" do
      assert Client.start({FakeRuntime, error: "no deno"}) == {:error, "no deno"}
    end

    test "returns an error for an executable that doesn't exist" do
      assert {:error, "can't start codemode runtime /nonexistent/codemode-runtime: " <> _} =
               Client.start(MissingRuntime)
    end

    test "returns an init error", %{tmp_dir: dir} do
      assert start(dir, [~s({"error":"init needs a \\"timeout_ms\\" integer"})]) ==
               {:error, ~s(init needs a "timeout_ms" integer)}
    end

    test "returns an error for another protocol", %{tmp_dir: dir} do
      assert {:error, "codemode runtime doesn't speak protocol 1: " <> _} =
               start(dir, [~s({"ok":{"protocol":2,"engine":"fake 2"}})])
    end

    test "returns a trap for a prelude that fails to load", %{tmp_dir: dir} do
      assert start(dir, [~s({"trap":"prelude failed: SyntaxError"})]) ==
               {:trap, "prelude failed: SyntaxError"}
    end
  end

  describe "call/3" do
    test "sends the method and arg", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, ~s({"ok":[]})])

      assert Client.call(client, "settle", %{"id" => 1, "ok" => true, "payload" => "hi"}) ==
               {:ok, []}

      assert [_init, %{"call" => call}] = requests(dir)

      assert call == %{
               "method" => "settle",
               "arg" => %{"id" => 1, "ok" => true, "payload" => "hi"}
             }
    end

    test "returns an error and leaves the codemode runtime running", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, ~s({"error":"TypeError: no"}), ~s({"ok":[1]})])

      assert Client.call(client, "boom", nil) == {:error, "TypeError: no"}
      assert Client.call(client, "echo", 1) == {:ok, [1]}
    end

    test "returns a response longer than one port line", %{tmp_dir: dir} do
      text = String.duplicate("a", 100_000)
      {:ok, client} = start(dir, [@init_ok, JSON.encode!(%{"ok" => text})])

      assert Client.call(client, "echo", nil) == {:ok, text}
    end

    test "returns a trap and kills the codemode runtime", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, ~s({"trap":"timeout"}), ~s({"ok":[]})])

      assert Client.call(client, "spin", nil) == {:trap, "timeout"}
      assert Port.info(client.port) == nil
      assert Client.call(client, "echo", 1) == {:trap, "codemode runtime is not running"}
    end

    test "returns a trap for a codemode runtime that exits without responding", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, "exit:3"])

      assert Client.call(client, "start", nil) == {:trap, "codemode runtime exited with status 3"}
    end

    test "returns a trap for a codemode runtime that exited between requests", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, "die:4"])
      await_exit(client.port)

      assert Client.call(client, "start", nil) == {:trap, "codemode runtime exited with status 4"}
    end

    test "returns a trap for an invalid response", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, "not json"])

      assert Client.call(client, "start", nil) ==
               {:trap, "codemode runtime wrote an invalid response: not json"}

      assert Port.info(client.port) == nil
    end

    test "returns a trap and kills a codemode runtime that doesn't respond", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok, "hang"], timeout_ms: 0)

      assert Client.call(client, "start", nil) == {:trap, "codemode runtime did not respond"}
      assert Port.info(client.port) == nil
    end
  end

  describe "stop/1" do
    test "closes the codemode runtime", %{tmp_dir: dir} do
      {:ok, client} = start(dir, [@init_ok])

      assert Client.stop(client) == :ok
      assert Client.stop(client) == :ok
      assert Client.call(client, "echo", 1) == {:trap, "codemode runtime is not running"}
    end
  end

  defp start(dir, actions, opts \\ []) do
    Client.start({FakeRuntime, log: log(dir), actions: actions}, opts)
  end

  defp log(dir), do: Path.join(dir, "requests.jsonl")

  defp requests(dir) do
    dir |> log() |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  defp await_exit(port, tries \\ 100) do
    cond do
      Port.info(port) == nil ->
        :ok

      tries == 0 ->
        flunk("the codemode runtime didn't exit")

      true ->
        Process.sleep(10)
        await_exit(port, tries - 1)
    end
  end
end
