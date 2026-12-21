defmodule Pea.Test.Sessions do
  @moduledoc """
  Waiting on what a test's own supervisor does to a session, and a store to restart it
  from.

  `Pea.start_session/1` starts an unsupervised process, so a restart is something a
  test arranges. The two pollers here are the only places the suite polls, and they
  exist for the same reason: a restart is a third process's work — that supervisor's,
  after the registry has unregistered the dead name — and neither the restart nor the
  unregistering announces itself to a subscriber, so there is no message to wait for. Shared rather than written
  per file because the contract they encode is one contract, and two copies of it would
  be two things to keep true.

  Both take the dead pid, because the registry unregisters on its own monitor: for a
  moment after the exit the id still resolves to the process that just died, so "a pid is
  registered" is not yet an answer. Deadlines rather than delays — a green run leaves on
  the first or second look.
  """

  import ExUnit.Assertions

  alias Pea.API.LoopbackServer
  alias Pea.Storage.Memory

  # As long as the socket waits in `Pea.Runtime.ServerTest`, and for the same reason: the
  # whole suite runs 32 of these at once and a loaded machine is not a failure.
  @deadline 2_000

  @doc """
  A store owned by the calling process, so it outlives the session that writes to it.

  Which is the whole arrangement `Pea.Storage.Memory` documents for a store worth
  restarting from. An `async: true` test gets its own, with no name to collide over.
  """
  @spec store() :: Pea.Storage.t()
  def store, do: {Memory, Memory.new()}

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"
  @external_resource @haiku_fixture
  @haiku_body File.read!(@haiku_fixture)

  @doc """
  A model answered by a loopback server replaying the captured haiku, on every call.

  The server is linked to the caller, and every request it takes arrives as
  `{:loopback_request, request}`. `opts` are `Pea.API.LoopbackServer.start/1`'s, for a
  test that wants a script of its own.
  """
  @spec haiku_model(keyword()) :: Pea.Model.t()
  def haiku_model(opts \\ []) do
    {:ok, server} = LoopbackServer.start(Keyword.put_new(opts, :body, @haiku_body))

    Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2", base_url: server.base_url)
  end

  @doc "What `haiku_model/1`'s server answers with, as text."
  @spec haiku() :: String.t()
  def haiku do
    "Falcon on the wire  \nSnow falls through the empty field  \nOne dark wing unfolds"
  end

  @doc """
  A session that will never call a model, for a test of what runs beside a turn.

  The model points at a port nothing listens on. `opts` are `Pea.start_session/1`'s.
  Stopped when the test exits. Returns the handle and the pid.
  """
  @spec idle_session(keyword()) :: {String.t(), pid()}
  def idle_session(opts \\ []) do
    model = Pea.Model.new(Pea.API.LocalMessages, "nobody", base_url: "http://127.0.0.1:9")
    {:ok, session} = Pea.start_session(Keyword.put_new(opts, :model, model))

    ExUnit.Callbacks.on_exit(fn -> Pea.stop_session(session) end)

    {session, Pea.whereis(session)}
  end

  @doc """
  One turn's events, in the order the session sent them, up to and including its `:turn_end`.

  Deliberately not a helper in `lib`: a real subscriber accumulates what it cares about
  as it arrives. Here rather than per test file because the protocol it encodes —
  `{:turn_end, _}` terminates a turn and nothing after it belongs to one — is one contract,
  and the copy in a `:live` suite that does not run by default is the copy that rots.

  `deadline` is per event, not per turn, which is what lets a compacting turn spend
  three model calls on the way to its last one without a longer budget than a plain one.

  ## Examples

      iex> send(self(), {:pea_session, "s1", {:turn_end, :stop}})
      iex> Pea.Test.Sessions.drain("s1")
      [{:turn_end, :stop}]
  """
  @spec drain(String.t(), non_neg_integer(), [tuple()]) :: [tuple()]
  def drain(session, deadline \\ @deadline, acc \\ []) do
    receive do
      {:pea_session, ^session, {:turn_end, _reason} = event} -> Enum.reverse([event | acc])
      {:pea_session, ^session, event} -> drain(session, deadline, [event | acc])
    after
      deadline -> flunk("the turn did not end within #{deadline}ms; got #{length(acc)} events")
    end
  end

  @doc """
  The pid a session was restarted as, once it is not `dead` any more.

  Takes the session id. Flunks if nothing takes the id within #{@deadline}ms.
  """
  @spec await_restart(String.t(), pid(), non_neg_integer()) :: pid()
  def await_restart(session, dead, deadline \\ @deadline) do
    case Pea.whereis(session) do
      pid when is_pid(pid) and pid != dead ->
        pid

      _not_yet when deadline <= 0 ->
        flunk("the session was not restarted within #{@deadline}ms")

      _not_yet ->
        Process.sleep(10)
        await_restart(session, dead, deadline - 10)
    end
  end

  @doc """
  `nil` once a dead session's handle has come free and nothing has taken it.

  Returns whatever holds the handle instead if something did, so a caller asserting `nil`
  says which process beat it. It looks twice, and the second look is the half that
  concludes something: a supervisor starts a replacement as soon as it sees the exit, and
  that replacement's first attempt at the handle can lose to the registry's cleanup and be
  retried — so "free once" is not yet "nothing is coming".
  """
  @spec await_free(String.t(), pid(), non_neg_integer()) :: pid() | nil
  def await_free(session, dead, deadline \\ @deadline) do
    case Pea.whereis(session) do
      ^dead when deadline <= 0 ->
        flunk("the handle was still registered to the dead process after #{@deadline}ms")

      ^dead ->
        Process.sleep(10)
        await_free(session, dead, deadline - 10)

      _free ->
        Process.sleep(20)
        Pea.whereis(session)
    end
  end
end
