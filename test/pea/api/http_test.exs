defmodule Pea.API.HTTPTest do
  @moduledoc """
  Covers the pool Pea starts: its child spec, its baseline, and that requests use it.

  Three claims, and the last one is the reason the others matter. `pools/1` and
  `child_spec/1` are pure and answer what Pea would start; only a request over a
  real socket answers whether it started the pool the sockets actually name.

  `Finch.find_pool/2` is what makes that assertable. Finch starts a pool per
  destination on first use, so a pool that exists for the loopback server's origin
  is proof a request was checked out of that Finch instance — and each
  `Pea.API.LoopbackServer` listens on a port of its own, so the origin is one no
  earlier test can have reached.
  """

  use ExUnit.Case, async: true

  alias Pea.API.Context
  alias Pea.API.HTTP
  alias Pea.API.LocalMessages
  alias Pea.Message
  alias Pea.API.LoopbackServer

  doctest HTTP

  describe "pools/1" do
    test "puts Pea's values under a host's" do
      assert %{default: pool} = HTTP.pools(%{default: [size: 200]})

      assert pool[:size] == 200
      assert pool[:count] == 1
      assert pool[:protocols] == [:http1]
      assert pool[:conn_max_idle_time] == 30_000
      assert pool[:start_pool_metrics?] == true
    end

    # The reason the merge is per key rather than over the map: a host sizing one
    # provider names that origin, and a pool built from its keyword list alone would
    # get Finch's defaults for everything else — HTTP/2 negotiable, no idle ceiling —
    # for the one origin the host cared enough about to configure.
    test "puts them under a key naming a single origin too" do
      pools = HTTP.pools(%{"https://api.anthropic.com" => [size: 200]})

      assert pools["https://api.anthropic.com"][:size] == 200
      assert pools["https://api.anthropic.com"][:protocols] == [:http1]
    end

    test "keeps a default pool for every origin the host did not name" do
      pools = HTTP.pools(%{"https://api.anthropic.com" => [size: 200]})

      assert pools[:default][:size] == 50
    end

    test "is Pea's baseline alone when the host has configured nothing" do
      assert HTTP.pools(%{}) == %{
               default: [
                 protocols: [:http1],
                 size: 50,
                 count: 1,
                 conn_max_idle_time: 30_000,
                 start_pool_metrics?: true
               ]
             }
    end
  end

  describe "child_spec/1" do
    test "is the pool, named for the module and sized by the merge" do
      assert %{id: HTTP, start: {Finch, :start_link, [opts]}} =
               HTTP.child_spec([])

      assert opts[:name] == HTTP
      assert opts[:pools] == HTTP.pools()
    end

    # The pool is Pea's, and the name is how every socket module finds it, so it is
    # not an option — a second name would be a pool nothing issues requests through.
    test "keeps its own name whatever it is passed" do
      assert %{start: {Finch, :start_link, [opts]}} =
               HTTP.child_spec(name: MyApp.Finch)

      assert opts[:name] == HTTP
    end
  end

  describe "the default pool" do
    # `size` is a concurrency limit here, not a throughput knob: a streaming generation
    # holds one HTTP/1 connection for its whole length, and past the limit Finch's
    # :pool_timeout fails the checkout rather than queueing it. The value that shipped
    # was 10, which capped a host at ten concurrent generations per provider without
    # saying so anywhere. Pinned as a floor, not a number: raising it is fine, and
    # dropping under Finch's own default of 50 is the regression.
    test "is sized at Finch's own default rather than under it" do
      assert %{default: pool} = HTTP.pools()
      assert pool[:size] >= 50
      assert pool[:count] == 1
      assert pool[:protocols] == [:http1]
    end

    # Saturation is what a cap that errors rather than queues fails by, so it has to be
    # readable: without this, `Finch.get_pool_status/2` reports nothing.
    test "collects the metrics a host needs to see the cap coming" do
      assert %{default: pool} = HTTP.pools()
      assert pool[:start_pool_metrics?] == true
    end
  end

  describe "a streaming request" do
    test "goes through the pool the application started" do
      {:ok, server} =
        LoopbackServer.start(script: LoopbackServer.sse("event: ping\ndata: {}\n\n"))

      destination = Finch.Pool.new(server.base_url)

      # Nothing has been checked out for this origin yet, which is what makes the
      # assertion after the request mean something.
      assert Finch.find_pool(HTTP, destination) == :error

      assert {:ok, _acc} =
               LocalMessages.request(
                 Context.new(messages: [Message.user("hi")]),
                 Pea.Model.new(LocalMessages, "pea-probe-2", base_url: server.base_url),
                 %LocalMessages.Credentials{token: nil}
               )
               |> HTTP.stream([], :none, fn _chunk, acc -> {:cont, acc} end)

      assert {:ok, pid} = Finch.find_pool(HTTP, destination)
      assert is_pid(pid)
    end
  end

  describe "stream/4" do
    setup do
      {:ok, server} =
        LoopbackServer.start(script: LoopbackServer.sse("event: ping\ndata: {}\n\n"))

      %{request: probe(server.base_url)}
    end

    test "hands every chunk to the callback and returns the accumulator", %{request: request} do
      assert {:ok, chunks} =
               HTTP.stream(request, [], [], fn chunk, acc -> {:cont, [chunk | acc]} end)

      assert [{:status, 200}, {:headers, _}, {:data, _} | _] = Enum.reverse(chunks)
    end

    test "a halt from the callback ends the request with the accumulator", %{request: request} do
      assert {:ok, :halted} =
               HTTP.stream(request, [], :none, fn _chunk, _acc -> {:halt, :halted} end)
    end

    test "a server that sends nothing is a :timeout after the model's receive timeout" do
      {:ok, server} = LoopbackServer.start(script: [:hang])
      request = probe(server.base_url)

      assert {:error, error, :none} =
               HTTP.stream(request, [receive_timeout: 50], :none, fn _c, acc ->
                 {:cont, acc}
               end)

      assert error.type == :timeout
      assert error.detail.reason in [:timeout, :request_timeout]
    end

    test "a refused connection is a :transport error naming the address" do
      port = LoopbackServer.unused_port()
      request = probe("http://127.0.0.1:#{port}")

      assert {:error, error, :none} =
               HTTP.stream(request, [], :none, fn _c, acc -> {:cont, acc} end)

      assert error.type == :transport
      assert error.message == "connection refused at 127.0.0.1:#{port}"
      assert error.detail == %{reason: :econnrefused, host: "127.0.0.1", port: port}
    end
  end

  defp probe(base_url), do: %{url: base_url <> "/probe", headers: [], body: ""}
end
