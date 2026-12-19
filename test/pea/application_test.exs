defmodule Pea.ApplicationTest do
  use ExUnit.Case, async: true

  alias Pea.API.Request

  # Everything asserted here is either a permanent child of the application
  # supervisor or a compile-time child spec. Nothing reads the *dynamic* state of
  # `Pea.API.RequestSupervisor`, which is the mistake the earlier version of this
  # file made: it asserted the supervisor had no children, but the supervisor is a
  # global singleton that `Pea.API.stream/2` starts children under, so any other
  # async test with a request in flight failed it — about 1 run in 9. A child
  # count describes a quiet moment; this suite never has a guaranteed one.

  describe "the supervision tree" do
    # What that pool is configured with is `Pea.API.HTTPTest`'s subject; here it is
    # only that the tree starts one, under the name every socket module reaches it by.
    test "starts the HTTP pool" do
      assert is_pid(Process.whereis(Pea.API.HTTP))
    end

    test "starts the request supervisor as a DynamicSupervisor" do
      assert is_pid(Process.whereis(Pea.API.RequestSupervisor))

      assert {Pea.API.RequestSupervisor, pid, :supervisor, [DynamicSupervisor]} =
               List.keyfind(
                 Supervisor.which_children(Pea.Supervisor),
                 Pea.API.RequestSupervisor,
                 0
               )

      assert is_pid(pid)
    end

    # The store is a global singleton every session without a `:storage` writes to, so
    # what it holds is not this suite's to assert — only that it answers.
    test "starts the store every session logs to without one of its own" do
      assert is_pid(Process.whereis(Pea.Storage.Default))
      assert {:ok, sessions} = Pea.Storage.list_sessions(Pea.Storage.default())
      assert is_list(sessions)
    end

    test "starts the registry sessions are found in" do
      assert is_pid(Process.whereis(Pea.Runtime.Registry))
      assert Pea.Runtime.Registry.whereis("no-such-session") == nil
    end

    test "starts the registry subscribers are kept in, with duplicate keys" do
      assert is_pid(Process.whereis(Pea.Runtime.Subscribers))

      # A unique registry refuses the second registration.
      key = "application-test-#{System.unique_integer()}"
      assert {:ok, _registry} = Registry.register(Pea.Runtime.Subscribers, key, nil)
      assert {:ok, _registry} = Registry.register(Pea.Runtime.Subscribers, key, nil)
    end

    # `Pea.start_session/1` starts each session's supervisor here, as a `:temporary`
    # child. A host that wants a restart places `Pea.Runtime.SessionSupervisor` in its
    # own tree.
    test "starts the supervisor sessions run under" do
      assert {Pea.Runtime.Sessions, pid, :supervisor, [DynamicSupervisor]} =
               List.keyfind(Supervisor.which_children(Pea.Supervisor), Pea.Runtime.Sessions, 0)

      assert is_pid(pid)
    end

    test "has exactly the children it declares, and no others" do
      names =
        Pea.Supervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {name, _pid, _type, _mods} -> name end)
        |> Enum.sort()

      # Finch's child spec uses its `name:` as the child id, so this is
      # Pea.API.HTTP rather than Finch.
      assert names ==
               Enum.sort([
                 Pea.API.HTTP,
                 Pea.API.RequestSupervisor,
                 Pea.Runtime.Registry,
                 Pea.Runtime.Sessions,
                 Pea.Runtime.Subscribers,
                 {Pea.Storage.Buffer, Pea.Storage.Default}
               ])
    end
  end

  describe "request processes are never restarted" do
    # The property the deleted child-count assertion was reaching for, and the one
    # that actually matters: an LLM request that dies must stay dead. A restart
    # re-issues the HTTP request, which re-bills — a supervisor silently retrying
    # a generation is a cost bug that no test downstream of it would catch.
    #
    # Asserted against the child spec rather than by killing a live request:
    # `restart: :temporary` is the whole mechanism, it is set once in `use
    # GenServer` (lib/pea/api/request.ex), and reading it is exact where racing a
    # kill against a supervisor's restart decision is not.
    test "Request declares restart: :temporary" do
      assert %{restart: :temporary} = Request.child_spec([])
    end

    test "the spec starts Pea.API.Request itself, so the policy is not on a wrapper" do
      assert %{id: Request, start: {Request, :start_link, [_]}} = Request.child_spec([])
    end
  end
end
