defmodule Pea.Runtime.ServerTest do
  @moduledoc """
  A session driving a whole turn, over a socket.

  `Pea.Core.step/2` is tested as a function elsewhere and `Pea.API.Request` is
  tested against captured bytes elsewhere; what is checked here is the process that
  joins them — that a message sent to a session comes back as a recorded turn, in
  the order it happened, and that the session is idle again afterwards.

  llama.cpp's captured haiku is the fixture throughout. Which provider served a turn
  is not something a session knows or could act on, so a second one would add a
  code path already covered a layer down.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Pea.Test.EntryFixtures, only: [with_seqs: 1]
  import Pea.Test.Sessions, only: [await_restart: 2, await_free: 2, store: 0]

  alias Pea.API.ToolDecl
  alias Pea.BackgroundTask
  alias Pea.Compactor.Summary
  alias Pea.Content
  alias Pea.Error
  alias Pea.Env.Local
  alias Pea.Message
  alias Pea.Core.State
  alias Pea.Runtime.Registry
  alias Pea.Runtime.SessionSupervisor
  alias Pea.Runtime.Subscribers
  alias Pea.Session.Entry
  alias Pea.Session.Log
  alias Pea.Session.Recorder
  alias Pea.Storage
  alias Pea.Test.BackgroundTasks
  alias Pea.Test.SSE
  alias Pea.API.LoopbackServer
  alias Pea.Test.Sessions
  alias Pea.Test.Tools
  alias Pea.Tool.Context
  alias Pea.Tool.ManageTask

  # A strategy that is always asked and never has anything to remove: the `:noop`
  # over a socket, which is the one compacting outcome that leaves no entry.
  defmodule NothingToRemove do
    @behaviour Pea.Compactor

    @impl Pea.Compactor
    def name, do: "nothing_to_remove"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(_context, _model, _opts), do: true

    @impl Pea.Compactor
    def compact(_entries, _model, _opts), do: :noop
  end

  # A strategy that raises. The compacting task dies, and the session has to read that
  # as a failed compaction without a result to read it from.
  defmodule Raising do
    @behaviour Pea.Compactor

    @impl Pea.Compactor
    def name, do: "raising"

    @impl Pea.Compactor
    def options, do: []

    @impl Pea.Compactor
    def should_compact?(_context, _model, _opts), do: true

    @impl Pea.Compactor
    def compact(_entries, _model, _opts), do: raise("the strategy has a bug")
  end

  # `Pea`'s own examples, run here rather than from a `test/pea_test.exs` holding this
  # one line. The front door's functions are this module's under shorter names, so the
  # suite that covers the server is the suite that covers them.
  doctest Pea

  # The support module this file drives sessions through. Its examples are executable
  # and nothing ran them: a module under `test/support` gets no `doctest` line unless a
  # suite claims it, and this is the suite whose helpers they are.
  doctest Pea.Test.Sessions

  @haiku_fixture "test/fixtures/llama_cpp_messages_haiku.sse"
  @tools_fixture "test/fixtures/llama_cpp_messages_haiku_tools.sse"

  # Read once at compile time; `@external_resource` is what keeps a refreshed capture
  # from being compiled past.
  @external_resource @haiku_fixture
  @external_resource @tools_fixture
  @haiku_body File.read!(@haiku_fixture)
  @tools_body File.read!(@tools_fixture)

  # The `--alias` both captures were recorded against, so a session here names the model
  # its replayed bytes came back from. llama.cpp takes no credentials.
  @model Pea.Model.new(Pea.API.LocalMessages, "pea-probe-2")

  # Match the ID returned by the synthetic stream.
  @tool_call_id "ExampleToolCall00000000000000000"

  # Preserve both spaces before each Markdown line break.
  @haiku "Falcon on the wire  \nSnow falls through the empty field  \nOne dark wing unfolds"

  # What the summarising call comes back with, in the compacting tests below.
  @summary "they asked six questions and got six answers"

  # Anything that waits on a socket waits this long, rather than `assert_receive`'s
  # 100ms: a turn here is a real connection, and the whole suite runs 32 of these at
  # once. It is a deadline, not a delay — a green run never spends it.
  @turn 2_000

  # A retry policy the retry tests can wait out: milliseconds where the default has
  # seconds, and no jitter so the waits the events report are exact.
  @retry [retry: [base_ms: 10, max_ms: 20, jitter: 0]]

  setup do
    %{body: @haiku_body}
  end

  # Session options at the top level and the model's own on the model, as
  # `Pea.start_session/1` takes them; the model options a test names under `:model_opts`
  # are merged over the defaults.
  defp start_session(server, opts \\ []) do
    {model_opts, session_opts} = Keyword.pop(opts, :model_opts, [])
    {supervised?, session_opts} = Keyword.pop(session_opts, :supervised, false)
    defaults = [base_url: server.base_url]
    model = %{@model | opts: Keyword.merge(defaults, model_opts)}
    session_opts = Keyword.put(session_opts, :model, model)

    if supervised?, do: supervised(session_opts), else: unsupervised(session_opts)
  end

  defp unsupervised(opts) do
    {:ok, session} = Pea.start_session(opts)

    on_exit(fn -> Pea.stop_session(session) end)

    session
  end

  # `supervised: true`, for the tests that kill a session and wait for the one that takes
  # its id. `Pea.start_session/1` starts a `:temporary` session supervisor, so a supervisor
  # of the test's own is what brings a session back after its restart intensity runs
  # out, which is how a host runs one. The child spec is
  # `Pea.Runtime.SessionSupervisor`'s, and its options are what a restart replays. The
  # test subscribes first, as a host does, unless it passes `subscribe: false`.
  defp supervised(opts) do
    {subscribe?, opts} = Keyword.pop(opts, :subscribe, true)
    session_id = Keyword.get_lazy(opts, :session_id, &Pea.Session.new_id/0)
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    if subscribe?, do: :ok = Pea.subscribe(session_id)

    opts = Keyword.put(opts, :session_id, session_id)
    {:ok, _pid} = DynamicSupervisor.start_child(sessions, {SessionSupervisor, opts})

    session_id
  end

  # A stored history, the shape a session leaves behind.
  defp seed(storage, entries), do: Storage.append(storage, entries)

  defp drain(session), do: Sessions.drain(session, @turn)

  defmodule Refusing do
    @moduledoc """
    A store that says no, on the operation its `store` term names.

    `:append` and `:read` refuse with a storage failure. `:taken` refuses every
    append with a taken seq. Every other read reports the session as new, so a
    session that crashed on an append comes back to an empty log.
    """

    @behaviour Storage

    @impl Storage
    def append(:append, _entries), do: {:error, {:storage_failure, :refused}}
    def append(:taken, [entry | _]), do: {:error, {:seq_taken, {entry.session_id, entry.seq}}}
    def append(_refuses, _entries), do: :ok

    @impl Storage
    def read_session(:read, _session_id), do: {:error, {:storage_failure, :refused}}
    def read_session(_refuses, session_id), do: {:error, {:unknown_session, session_id}}

    @impl Storage
    def list_sessions(_refuses), do: {:ok, []}

    @impl Storage
    def delete_session(_refuses, _session_id), do: :ok
  end

  # One entry, with its id and parent spelled out, in a session id of its own.
  # `Pea.Test.EntryFixtures` builds these against a fixed session id and says why;
  # a session that has to be *registered* needs one nothing else in the suite holds.
  defp stored_entry(session_id, text, seq \\ 0) do
    Entry.user_message(seq: seq, session_id: session_id, message: Message.user(text))
  end

  # `count` closed exchanges in a session id of its own, seqs 0 upwards — a
  # history `Pea.Compactor.Summary` has something to summarise.
  # Built here rather than with the fixtures' own builders, because those are fixed
  # to one session id and these entries need their own.
  defp exchanges(session_id, count) do
    Enum.flat_map(1..count//1, fn index ->
      [
        Entry.user_message(
          session_id: session_id,
          message: Message.user("ask #{index}")
        ),
        Entry.assistant_message(
          session_id: session_id,
          message: Message.assistant([Content.text("answer #{index}")], stop_reason: :stop)
        )
      ]
    end)
    |> with_seqs()
  end

  defp compacting_session_id, do: "compacting-#{System.unique_integer([:positive])}"

  # A 401 in the wire's own shape: the whole of what a failed generation needs to be,
  # since llama.cpp takes no credentials and so cannot refuse a call before it is sent.
  defp refused do
    LoopbackServer.error(
      401,
      ~s({"error":{"type":"authentication_error","message":"Invalid API Key"}})
    )
  end

  # A 500 in the wire's own shape: the failure `Pea.Retry.retryable?/1` accepts that
  # llama-server can send, so a retry here is a real second connection.
  defp server_error do
    LoopbackServer.error(500, ~s({"error":{"type":"server_error","message":"busy"}}))
  end

  # A 200 with no content, ended with the stop reason a Messages endpoint refuses a
  # history with. The answering shape is `Pea.Test.SSE.text_response/1`.
  defp overflowed, do: SSE.stopped("model_context_window_exceeded")

  # One string per message in a decoded Messages body: what a history *says*, which is
  # the only thing the compacting assertions are about. A non-text block reads as "" so
  # a request carrying one is still a list the same length.
  defp texts(body), do: Enum.map(body["messages"], &text_of/1)

  defp text_of(message), do: Enum.map_join(message["content"], &(&1["text"] || ""))

  describe "one full turn" do
    test "records the message, forwards the generation, and ends idle", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      assert :ok = Pea.send(session, "Write a haiku about recursion.")

      assert [:turn_start | events] = drain(session)

      # Every one of these came from the session process, so this is the order they
      # happened in: the user's turn is recorded before the generation starts, the
      # assistant's before the turn ends, and the deltas in between.
      assert events |> Enum.map(&elem(&1, 0)) |> Enum.dedup() ==
               [:entries, :text_start, :text_delta, :text_end, :message_end, :entries, :turn_end]

      assert [{:entries, [%Entry.UserMessage{} = user]} | _rest] = events
      assert Message.text(user.message) == "Write a haiku about recursion."

      assert {:message_end, :stop, message} = Enum.find(events, &(elem(&1, 0) == :message_end))
      assert {:entries, [%Entry.AssistantMessage{} = assistant]} = Enum.at(events, -2)
      assert assistant.message == message
      assert {user.seq, assistant.seq} == {0, 1}
      assert List.last(events) == {:turn_end, :stop}

      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "the request carries the session's system prompt and the message", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server, system: "Answer in one sentence.")

      :ok = Pea.send(session, "hi")

      assert_receive {:loopback_request, request}, @turn
      request = JSON.decode!(request.body)

      assert request["system"] == "Answer in one sentence."

      assert request["messages"] == [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]}
             ]
    end

    test "the second turn sends the first one back as history", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.send(session, "first")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      :ok = Pea.send(session, "second")

      assert_receive {:loopback_request, _first}, @turn
      assert_receive {:loopback_request, second}, @turn

      assert JSON.decode!(second.body)["messages"] |> Enum.map(& &1["role"]) ==
               ["user", "assistant", "user"]
    end
  end

  # Two responses for one turn, which is the whole shape of a tool turn: the model
  # asks, and then — with the result in hand — answers. The second script repeats, so
  # a session that made a third call is answered rather than left hanging on a socket.
  #
  # The scripts and the `:tools` are one helper because they are one fact: the capture
  # calls `get_weather`, so the session has to be given the module that answers it.
  # A tool blocked on its `:reporter` is also the deterministic way to hold a session
  # mid-turn, which is what the steering tests use it for.
  #
  # `:weather` is this helper's own key, holding the options the tool is configured with
  # — the only way into a tool's `context.opts` now that a session has no list of its
  # own. Callers name it rather than building the pair themselves, so the tool and its
  # options stay in the one place that knows which module answers the capture.
  defp weather_session(body, opts \\ []) do
    {:ok, server} =
      LoopbackServer.start(scripts: [asks_for_weather(), LoopbackServer.sse(body)])

    {weather, opts} = Keyword.pop(opts, :weather, [])

    start_session(server, Keyword.put(opts, :tools, [{Tools.Weather, weather}]))
  end

  defp asks_for_weather, do: LoopbackServer.sse(@tools_body)

  # A generation asking for `bash`, synthesized because no committed capture calls it:
  # every one of those asks for `get_weather`, and the two tests below need the tool this
  # build actually ships — one to prove it does not run when it was not declared, one to
  # prove an interrupt reaches the command when it was.
  defp asks_for_bash(command) do
    SSE.tool_call("tooluse_invented", "bash", %{"command" => command})
  end

  # Kills a batch task the way a crash would, and waits for everything the task was
  # holding to go with it. One of those is `Pea.Tool.Runner`'s per-batch supervisor,
  # which a brutal kill takes down with an abnormal reason — so it reports its own death,
  # and this captures the report rather than leaving a crash a test arranged in the
  # suite's output, the way `Pea.Tool.RunnerTest` captures a crashing tool's.
  #
  # The waiting is what makes the capture reliable: returning before the report is logged
  # would let it out. The session's task supervisor is not waited on: it outlives every
  # batch.
  defp kill_batch(%Task{pid: pid}) do
    {:links, links} = Process.info(pid, :links)

    held =
      for link <- links,
          Registry.id_of(link) == nil,
          do: {link, Process.monitor(link)}

    capture_log(fn ->
      Process.exit(pid, :kill)

      for {link, monitor} <- held do
        assert_receive {:DOWN, ^monitor, :process, ^link, _reason}, @turn
      end
    end)

    :ok
  end

  # Kills a session the way a crash would, and waits for its session supervisor to shut
  # its task supervisor down. The session supervisor reports the crash, a report a test
  # arranged, so it is captured rather than left in the suite's output.
  defp kill_session(pid) do
    background_tasks_sup = Registry.whereis({:background_tasks, Registry.id_of(pid)})
    monitor = Process.monitor(pid)
    sup_monitor = Process.monitor(background_tasks_sup)

    capture_log(fn ->
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      assert_receive {:DOWN, ^sup_monitor, :process, ^background_tasks_sup, :shutdown}, @turn
    end)

    :ok
  end

  describe "a turn that uses tools" do
    test "builds its tools with codemode exposure", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      codemode = [runtime: SomeRuntime]

      session =
        start_session(server,
          tools: [{Tools.Weather, codemode: :on, a: 1}, {Tools.Echo, codemode: :only}],
          codemode: codemode
        )

      assert {:idle, data} = :sys.get_state(Pea.whereis(session))

      assert data.tools == [
               {Tools.Weather, a: 1},
               {Pea.Tool.Codemode,
                runtime: SomeRuntime, shared: [{Tools.Weather, a: 1}], exclusive: [Tools.Echo]}
             ]

      assert data.core |> State.context() |> Map.fetch!(:tools) |> Enum.map(& &1.name) ==
               ["get_weather", "codemode"]
    end

    test "builds the context its tools run in from :root and its id", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)

      # No turn is taken here: what is being checked is what a tool would be handed, and
      # the context is built when the session starts.
      session = start_session(server, tools: [{Tools.Weather, a: 1}], root: "/tmp")

      assert {:idle, data} = :sys.get_state(Pea.whereis(session))

      # `progress` is the session itself, which is why the context is built in `init/1`:
      # a tool reports from its own task, so the destination cannot be whoever is running.
      # `session` is the same pid, for a tool that starts a background task.
      #
      # `opts` is empty, and stays empty for the life of the session: a session sets
      # nothing there, because the options belong to one tool rather than to the batch.
      # `Pea.Tool.Runner` fills it in per call from the tool that call resolved to.
      assert data.tool_context == %Context{
               root: "/tmp",
               session_id: session,
               session: Pea.whereis(session),
               progress: Pea.whereis(session),
               env: Local.env("/tmp"),
               opts: [],
               session_opts: [
                 root: "/tmp",
                 model: State.model(data.core),
                 storage: data.storage,
                 retry: data.retry_policy
               ]
             }

      # Kept as given, options and all, so the runner has them when it builds each call's
      # context. The declarations the model is offered were read off `spec/1` in `init/1`.
      assert data.tools == [{Tools.Weather, a: 1}]

      # And the working directory otherwise, read here rather than wherever a tool
      # happens to run.
      assert {:idle, default} = :sys.get_state(Pea.whereis(start_session(server)))

      assert default.tool_context.root == File.cwd!()
    end

    test "records the calls, runs them, and answers with the results", %{body: body} do
      session = weather_session(body)

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      events = drain(session)
      entries = for {:entries, entries} <- events, do: entries

      assert [
               [%Entry.UserMessage{} = user],
               [%Entry.AssistantMessage{} = asked],
               [%Entry.ToolResult{} = result],
               [%Entry.AssistantMessage{} = answered]
             ] = entries

      assert Enum.map([user, asked, result, answered], & &1.seq) == [0, 1, 2, 3]

      assert [call] = Message.tool_calls(asked.message)
      assert {call.name, call.arguments} == {"get_weather", %{"city" => "Melbourne"}}
      assert call.id == @tool_call_id
      assert result.tool_call_id == call.id
      refute result.error?

      # The tool really ran: this is `Pea.Test.Tools.Weather`'s own sentence, built
      # from the city the recorded model asked about.
      assert result.content == [Pea.Content.text("Melbourne: 14 degrees, raining")]

      assert List.last(events) == {:turn_end, :stop}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    # A minute-long tool used to be a minute of silence. What a subscriber gets now is
    # what the tool read, as it read it, keyed by the call it belongs to — and before the
    # result, which is the one ordering the event promises.
    test "announces what a running tool printed, before its result", %{body: body} do
      session = weather_session(body, weather: [chunks: ["compiling\n", "ok\n"]])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      events = drain(session)

      chunks = for {:tool_output, @tool_call_id, chunk} <- events, do: chunk

      assert chunks == ["compiling\n", "ok\n"]

      assert Enum.find_index(events, &match?({:tool_output, _, _}, &1)) <
               Enum.find_index(events, &match?({:entries, [%Entry.ToolResult{}]}, &1))
    end

    test "a tool that reports nothing produces no output events", %{body: body} do
      session = weather_session(body)

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      refute Enum.any?(drain(session), &match?({:tool_output, _, _}, &1))
    end

    # Two senders write into the session's mailbox — the call's own task and the batch —
    # and `{:emit, entries}` is an internal event that jumps the mailbox ahead of both.
    # So a chunk that arrives after its batch is dropped rather than announced after the
    # result it belongs to.
    test "a chunk that outlived its batch is dropped", %{body: body} do
      session = weather_session(body)
      pid = Pea.whereis(session)

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      send(pid, {:pea_tool, @tool_call_id, {:output, "too late\n"}})

      # Still answering, which is what says the message was handled rather than having
      # crashed the session on a clause it does not match.
      assert {:idle, _data} = :sys.get_state(pid)
      refute_received {:pea_session, ^session, {:tool_output, _, _}}
    end

    # The id is checked against the batch, not trusted: a session announcing output for a
    # call it is not running would let anything holding its pid write to its subscribers.
    test "output for a call that is not running is dropped", %{body: body} do
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, tool}, @turn

      send(Pea.whereis(session), {:pea_tool, "call_from_nowhere", {:output, "boo\n"}})
      send(tool, {:tool_go, tool_call_id})

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:tool_output, "call_from_nowhere", _}}
    end

    test "forwards both generations' events, in the order they happened", %{body: body} do
      session = weather_session(body)

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      # The two `:entries` in the middle are three groups deduplicated — the assistant
      # message with its tool call, then the result — which the test above asserts
      # individually. What this one says is that a turn is two generations with a tool
      # run between them, all of it from one sender in one order. The capture thinks
      # before it calls, and its thinking block closes after the tool block opens, so
      # the first generation's events are those two blocks interleaved as the model
      # sent them.
      assert [:turn_start | events] = drain(session)

      assert events |> Enum.map(&elem(&1, 0)) |> Enum.dedup() ==
               [
                 :entries,
                 :thinking_start,
                 :thinking_delta,
                 :toolcall_start,
                 :toolcall_delta,
                 :thinking_end,
                 :toolcall_end,
                 :message_end,
                 :entries,
                 :text_start,
                 :text_delta,
                 :text_end,
                 :message_end,
                 :entries,
                 :turn_end
               ]
    end

    test "declares each tool with the options it was given", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server, tools: [{Tools.Configured, limit: 3}])

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, request}, @turn
      assert [declared] = JSON.decode!(request.body)["tools"]
      assert declared["description"] == "Reports its :limit, 3"
    end

    test "declares the modules it was given, and sends the result back", %{body: body} do
      session = weather_session(body)

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, first}, @turn
      assert_receive {:loopback_request, second}, @turn

      # The declaration is the module's own `spec/1`, which is what makes a session's
      # `:tools` a list of modules: what the model is told and what answers it cannot
      # drift apart.
      assert [declared] = JSON.decode!(first.body)["tools"]
      assert declared["name"] == "get_weather"
      assert declared["input_schema"] == Tools.Weather.spec([]).input_schema

      second = JSON.decode!(second.body)

      assert Enum.map(second["messages"], & &1["role"]) == ["user", "assistant", "user"]
      assert [%{"type" => "tool_result"} = sent] = List.last(second["messages"])["content"]
      assert sent["tool_use_id"] == @tool_call_id
      assert sent["content"] == [%{"type" => "text", "text" => "Melbourne: 14 degrees, raining"}]

      # No `is_error`, which is the wire's spelling of "the tool failed".
      refute Map.has_key?(sent, "is_error")
    end

    test "runs only what it declared, whatever the model asks for", %{body: body} do
      # A model asking for a tool the session never offered it. Implausible from a
      # well-behaved provider and the exact case that must not run: this build ships
      # `bash`, so a session that fell back to the registry rather than to its own
      # (empty) list would run the command below.
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(asks_for_bash("echo ran-anyway")),
            LoopbackServer.sse(body)
          ]
        )

      session = start_session(server)

      :ok = Pea.send(session, "hi")

      events = drain(session)
      [result] = for {:entries, [%Entry.ToolResult{} = result]} <- events, do: result

      assert result.error?
      assert result.content == [Pea.Content.text("no such tool: bash")]

      # The first request offered nothing, and the turn still finished: an unanswerable
      # call is answered rather than dropped, because a `tool_use` block with no result
      # is a request no provider accepts.
      assert_receive {:loopback_request, first}, @turn
      refute Map.has_key?(JSON.decode!(first.body), "tools")
      assert List.last(events) == {:turn_end, :stop}
    end

    test "logs a tool's image and sends it back in the next request", %{body: body} do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(SSE.tool_call("tooluse_picture", "picture", %{})),
            LoopbackServer.sse(body)
          ]
        )

      session = start_session(server, tools: [Tools.Picture])

      :ok = Pea.send(session, "show me")

      events = drain(session)
      [result] = for {:entries, [%Entry.ToolResult{} = result]} <- events, do: result

      assert result.content == [
               Content.text("a picture"),
               Content.image(Tools.Picture.png(), "image/png")
             ]

      assert_receive {:loopback_request, _first}, @turn
      assert_receive {:loopback_request, second}, @turn

      assert [%{"type" => "tool_result"} = sent] =
               List.last(JSON.decode!(second.body)["messages"])["content"]

      assert sent["content"] == [
               %{"type" => "text", "text" => "a picture"},
               %{
                 "type" => "image",
                 "source" => %{
                   "type" => "base64",
                   "media_type" => "image/png",
                   "data" => Base.encode64(Tools.Picture.png())
                 }
               }
             ]
    end

    test "holds a message that arrives while tools are running", %{body: body} do
      # The reporter is one of the tool's own options, so it reaches it as `context.opts`,
      # and a tool that has not returned is the only thing that makes the state below
      # observable at all.
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, tool}, @turn
      assert {:executing_tools, data} = :sys.get_state(Pea.whereis(session))

      # The batch is held while it runs, which is what an answer for a run that died is
      # built from.
      assert Enum.map(data.tool_calls, & &1.id) == [tool_call_id]

      :ok = Pea.send(session, "and Sydney?")
      send(tool, {:tool_go, tool_call_id})

      # One turn: the held message goes out with the tool result, in the request that
      # follows the run, rather than waiting for the answer to the first.
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _reason}}

      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn
      refute_received {:loopback_request, _next_turn}

      texts =
        for message <- JSON.decode!(answered.body)["messages"],
            block <- message["content"],
            text = block["text"],
            do: text

      assert List.last(texts) == "and Sydney?"
    end

    test "answers every call itself when the run dies", %{body: body} do
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, _tool}, @turn
      assert {:executing_tools, data} = :sys.get_state(Pea.whereis(session))

      kill_batch(data.foreground_task)

      assert_receive {:pea_session, ^session, {:entries, [%Entry.ToolResult{} = result]}}, @turn

      assert result.error?
      assert result.tool_call_id == tool_call_id

      assert result.content == [
               Pea.Content.text("get_weather: the tool run died before answering: :killed")
             ]

      # And the turn carries on from those results rather than stopping or hanging: the
      # log is sendable, so the model gets to hear what happened.
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "runs a second batch, and answers that one when it dies", %{body: body} do
      # The same capture twice, so the model asks again and the loop goes round a second
      # time: three model calls in one turn, which is the alternation the two states are
      # for. The death is here rather than in a turn of its own because a *second* batch
      # dying is the case where a session could answer from the batch before it.
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            asks_for_weather(),
            asks_for_weather(),
            LoopbackServer.sse(body)
          ]
        )

      session = start_session(server, tools: [{Tools.Weather, reporter: self()}])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, first}, @turn
      send(first, {:tool_go, tool_call_id})

      # The id is the capture's, replayed, so what tells the two batches apart is the
      # task each ran in.
      assert_receive {:tool_started, ^tool_call_id, second}, @turn
      assert second != first

      assert {:executing_tools, data} = :sys.get_state(Pea.whereis(session))
      kill_batch(data.foreground_task)

      # One error result, for the one call outstanding.
      assert_receive {:pea_session, ^session, {:entries, [%Entry.ToolResult{error?: true}]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "forwards :tool_timeout to the tool runner", %{body: body} do
      {:ok, server} =
        LoopbackServer.start(scripts: [asks_for_weather(), LoopbackServer.sse(body)])

      session =
        start_session(server,
          tools: [{Tools.Weather, reporter: self()}],
          tool_timeout: 50
        )

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, _pid}, @turn

      assert_receive {:pea_session, ^session, {:entries, [%Entry.ToolResult{} = result]}}, @turn
      assert result.error?
      assert result.tool_call_id == tool_call_id

      assert result.content == [
               Pea.Content.text("get_weather: killed after 50ms without returning a result")
             ]

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "accepts nil and rejects invalid :tool_timeout values" do
      {:ok, session} =
        Pea.start_session(
          model: @model,
          storage: store(),
          tool_timeout: nil
        )

      assert {:idle, %{tool_timeout: nil}} = :sys.get_state(Pea.whereis(session))
      :ok = Pea.stop_session(session)

      capture_log(fn ->
        for bad <- [0, -1, 1.5, :infinity, "500"] do
          assert {:error, %ArgumentError{message: message}} =
                   Pea.start_session(
                     model: @model,
                     storage: store(),
                     tool_timeout: bad
                   )

          assert message =~ ":tool_timeout"
        end
      end)
    end
  end

  describe "a message that arrives mid-turn" do
    test "waits for the generation in flight, and starts the next turn in order", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      # All three casts are in the mailbox before the first is handled, and handling it
      # queues the internal effects that reach `:streaming` — which gen_statem
      # delivers ahead of the second cast. So the second and third are held here
      # without the test having to arrange a slow server for it.
      :ok = Pea.send(session, "first")
      :ok = Pea.send(session, "second")
      :ok = Pea.send(session, "third")

      # Two turns for three messages: the two that waited started the second turn
      # together, each as its own entry.
      for _turn <- 1..2, do: assert_receive({:pea_session, ^session, {:turn_end, :stop}}, @turn)

      assert_receive {:loopback_request, _first}, @turn
      assert_receive {:loopback_request, second}, @turn

      said =
        for %{"role" => "user"} = message <- JSON.decode!(second.body)["messages"],
            do: hd(message["content"])["text"]

      # A user message each, in the order they were sent, and one request for the two:
      # a list that released its newest first would put them the other way round, and
      # one that released one per turn would have made a third request.
      assert said == ["first", "second", "third"]

      refute_received {:loopback_request, _third}
    end

    test "holds every one of them, and delivers them before the next call", ctx do
      ref =
        :telemetry_test.attach_event_handlers(self(), [[:pea, :session, :steering, :released]])

      # A blocked tool rather than a slow server: the session is in `:executing_tools`
      # until this test says otherwise, so every cast below is certainly held and the
      # list can be read afterwards without racing the turn.
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "1")
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      for n <- 2..10, do: :ok = Pea.send(session, "#{n}")

      # Nine held, and none of them let go: `:ok` from `Pea.send/2` means the message
      # will be answered.
      assert {:executing_tools, data} = :sys.get_state(Pea.whereis(session))

      assert Enum.map(data.queued_messages, fn {:user_message, m} -> Message.text(m) end) ==
               ~w(2 3 4 5 6 7 8 9 10)

      send(tool, {:tool_go, tool_call_id})

      # One turn for all ten: the nine go out with the tool result, in the same
      # request, rather than waiting for the answer to the first.
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _reason}}

      assert_receive {[:pea, :session, :steering, :released], ^ref, measurements, metadata},
                     @turn

      assert measurements == %{released: 9}
      assert metadata == %{session_id: session}

      # And that really is what went out: the result first, then a user message each,
      # in the order they were sent.
      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn
      refute_received {:loopback_request, _third}

      messages = JSON.decode!(answered.body)["messages"]

      assert [%{"role" => "user"}, %{"role" => "assistant"}, result | held] = messages
      assert [%{"type" => "tool_result"}] = result["content"]
      assert Enum.map(held, &text_of/1) == Enum.map(2..10, &Integer.to_string/1)

      assert {:idle, released} = :sys.get_state(Pea.whereis(session))
      assert released.queued_messages == []
    end
  end

  describe "turn start and queue events" do
    test "a send to an idle session starts a turn before its entries", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert [:turn_start, {:entries, [%Entry.UserMessage{}]} | _rest] = events
      assert Enum.count(events, &(&1 == :turn_start)) == 1
    end

    test "a notification to an idle session starts a turn", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.notify(session, "build finished", source: "ci")

      assert [:turn_start, {:entries, [%Entry.Notification{}]} | _rest] = drain(session)
    end

    test "a resumed log that owes a turn starts one", %{body: body} do
      storage = store()
      session_id = Pea.Session.new_id()
      :ok = Storage.append(storage, [stored_entry(session_id, "e1")])

      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server, storage: storage, session_id: session_id)

      assert_receive {:pea_session, ^session, :turn_start}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "a message sent mid-turn is reported with the whole queue", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:pea_session, ^session, :turn_start}, @turn
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      :ok = Pea.send(session, "second")
      :ok = Pea.notify(session, "third", source: "ci")

      assert_receive {:pea_session, ^session, {:queued_messages, [{:user_message, second}]}}
      assert Message.text(second) == "second"

      assert_receive {:pea_session, ^session,
                      {:queued_messages, [{:user_message, _}, {:notification, "ci", _}]}}

      send(tool, {:tool_go, tool_call_id})

      # Released into the log before the next call, in the same turn.
      assert_receive {:pea_session, ^session, {:queued_messages, []}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, :turn_start}
    end

    test "a queue left at the turn's end starts the next turn", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.send(session, "first")
      :ok = Pea.send(session, "second")

      events = drain(session)
      assert [:turn_start | _] = events
      assert Enum.any?(events, &match?({:queued_messages, [{:user_message, _}]}, &1))

      assert [:turn_start, {:queued_messages, []}, {:entries, [%Entry.UserMessage{}]} | _] =
               drain(session)
    end

    test "a stop interrupt reports the dropped queue as empty", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, _tool_call_id, _tool}, @turn

      :ok = Pea.send(session, "never mind")
      assert_receive {:pea_session, ^session, {:queued_messages, [_held]}}, @turn

      assert :ok = Pea.interrupt(session, :stop)

      assert_receive {:pea_session, ^session, {:queued_messages, []}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
    end

    test "a stop with nothing queued reports no queue", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, _tool_call_id, _tool}, @turn

      assert :ok = Pea.interrupt(session, :stop)

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      refute_received {:pea_session, ^session, {:queued_messages, _}}
    end
  end

  describe "a notification" do
    test "starts a turn on an idle session and is recorded before the call", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.notify(session, "build finished", source: "ci")

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "ci"
      assert Message.text(Message.user(entry.content)) == "build finished"
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, request}, @turn
      assert [%{"role" => "user"} = message] = JSON.decode!(request.body)["messages"]

      assert message["content"] == [
               %{"type" => "text", "text" => "[notification from ci]"},
               %{"type" => "text", "text" => "build finished"}
             ]

      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "the source defaults to host, and a list of blocks is sent as it is", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      :ok = Pea.notify(session, [Content.text("look"), Content.image(<<137, 80>>, "image/png")])

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "host"
      assert [%Content.Text{}, %Content.Image{}] = entry.content
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "a session that is not running says so" do
      assert Pea.notify("no-such-session", "hello") == {:error, :not_found}
    end

    # Held like a user message, and delivered where a user message is: after the
    # results of the batch it arrived during, in the request that carries them.
    test "during a batch, lands after the results and before the next call", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      :ok = Pea.notify(session, "the forecast service restarted", source: "ops")

      assert {:executing_tools, %{queued_messages: [{:notification, "ops", _}]}} =
               :sys.get_state(Pea.whereis(session))

      send(tool, {:tool_go, tool_call_id})

      assert_receive {:pea_session, ^session, {:entries, [%Entry.ToolResult{}]}}, @turn
      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{}]}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _reason}}

      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn
      refute_received {:loopback_request, _next}

      assert [%{"role" => "user"}, %{"role" => "assistant"}, result, notification] =
               JSON.decode!(answered.body)["messages"]

      assert [%{"type" => "tool_result"}] = result["content"]
      assert text_of(notification) == "[notification from ops]the forecast service restarted"
    end

    # The generation in flight never sees it; the call after the batch does.
    test "during a generation, waits for the batch that follows", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      :ok = Pea.notify(session, "the forecast service restarted", source: "ops")
      assert_receive {:loopback_request, asked}, @turn
      refute JSON.decode!(asked.body)["messages"] |> Enum.any?(&(text_of(&1) =~ "notification"))

      assert_receive {:tool_started, tool_call_id, tool}, @turn
      send(tool, {:tool_go, tool_call_id})

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, answered}, @turn
      assert JSON.decode!(answered.body)["messages"] |> List.last() |> text_of() =~ "notification"
    end

    test "held with a user message during one batch, they land in arrival order", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      :ok = Pea.notify(session, "first", source: "ops")
      :ok = Pea.send(session, "second")
      :ok = Pea.notify(session, "third", source: "ci")

      assert {:executing_tools,
              %{
                queued_messages: [
                  {:notification, "ops", _},
                  {:user_message, _},
                  {:notification, "ci", _}
                ]
              }} =
               :sys.get_state(Pea.whereis(session))

      send(tool, {:tool_go, tool_call_id})
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn

      assert [_ask, _asked, _result | held] = JSON.decode!(answered.body)["messages"]

      assert Enum.map(held, &text_of/1) == [
               "[notification from ops]first",
               "second",
               "[notification from ci]third"
             ]
    end

    test "a stop interrupt drops it", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, _tool_call_id, _tool}, @turn
      assert_receive {:loopback_request, _abandoned}, @turn

      :ok = Pea.notify(session, "never mind", source: "ops")

      assert {:executing_tools, %{queued_messages: [_held]}} =
               :sys.get_state(Pea.whereis(session))

      assert :ok = Pea.interrupt(session, :stop)
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert {:idle, %{queued_messages: []}} = :sys.get_state(Pea.whereis(session))
      refute_received {:loopback_request, _next}
    end
  end

  # A session with an echo task started under it by hand, from the test process, as a
  # tool would from inside a batch. `Pea.BackgroundTask.start/4` is the seam, and the
  # reporter is this process, so the task's lifecycle is observable.
  defp session_with_task(body, opts \\ []) do
    {:ok, server} = LoopbackServer.start(body: body)
    session = start_session(server, opts)

    {:ok, id, actions} =
      BackgroundTasks.start(
        Pea.whereis(session),
        BackgroundTasks.Echo,
        [reporter: self()],
        "call_1"
      )

    assert_receive {:pea_session, ^session, {:task_started, ^id, %{kind: "echo"}}}, @turn

    {session, id, actions}
  end

  defp task_pid(session, id), do: Registry.whereis({session, id})

  # An echo task started in whatever state the session is in, for an interrupt to keep.
  defp kept_task(session) do
    {:ok, id, _actions} =
      BackgroundTasks.start(Pea.whereis(session), BackgroundTasks.Echo, [reporter: self()], nil)

    id
  end

  defp assert_kept(session, id) do
    assert Enum.any?(Pea.tasks(session), &(&1.id == id))
    refute_received {:pea_session, ^session, {:task_stopped, ^id, _reason}}
    refute_received {:task_terminated, _reason}
  end

  describe "a background task" do
    test "is started by a tool under the session the tool runs in", %{body: body} do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(SSE.tool_call("tooluse_invented", "launch", %{})),
            LoopbackServer.sse(body)
          ]
        )

      session = start_session(server, tools: [Tools.Launcher])

      :ok = Pea.send(session, "start an echo")

      events = drain(session)
      [result] = for {:entries, [%Entry.ToolResult{} = result]} <- events, do: result

      refute result.error?
      assert [%Pea.Content.Text{text: "started " <> rest}] = result.content
      assert [id, "Actions: send, finish, stop, logs"] = String.split(rest, ". ")

      assert {:task_started, id, %{kind: "echo", summary: "echoed 0 messages"}} in events
      assert List.last(events) == {:turn_end, :stop}

      assert [%{id: ^id, kind: "echo", summary: "echoed 0 messages", actions: actions}] =
               Pea.tasks(session)

      assert Enum.map(actions, &elem(&1, 0)) == ["send", "finish", "stop", "logs"]
    end

    test "is listed, acted on, and stopped through the front door", %{body: body} do
      {session, id, actions} = session_with_task(body)

      assert Enum.map(actions, &elem(&1, 0)) == ["send", "finish", "stop", "logs"]
      assert [%{id: ^id, kind: "echo"}] = Pea.tasks(session)

      assert {:ok, "echo: hi"} = Pea.task_action(session, id, "send", %{"text" => "hi"})
      assert_receive {:pea_session, ^session, {:task_output, ^id, "hi\n"}}, @turn
      assert [%{summary: "echoed 1 messages"}] = Pea.tasks(session)

      assert {:ok, "hi\n"} = Pea.task_action(session, id, "logs")
      assert Pea.task_action(session, "tnone0", "logs") == {:error, :not_found}

      assert {:ok, stopped} = Pea.task_action(session, id, "stop")
      assert stopped == "stopped #{id} (echo: echoed 1 messages)"

      assert_receive {:pea_session, ^session, {:task_stopped, ^id, :shutdown}}, @turn
      assert_receive {:task_terminated, :shutdown}, @turn
      assert Pea.tasks(session) == []
      assert Pea.task_action(session, id, "logs") == {:error, :not_found}
    end

    test "a refused init is the caller's error, and no task", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      assert BackgroundTasks.start(Pea.whereis(session), BackgroundTasks.Echo, [fail: :nope], nil) ==
               {:error, :nope}

      refute_received {:pea_session, ^session, {:task_started, _id, _info}}
      assert Pea.tasks(session) == []
    end

    test "its notification starts a turn on an idle session", %{body: body} do
      {session, id, _actions} = session_with_task(body)

      assert {:ok, "finishing"} = Pea.task_action(session, id, "finish")

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "task:#{id}"
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:pea_session, ^session, {:task_stopped, ^id, :normal}}, @turn

      assert_receive {:loopback_request, request}, @turn
      assert [message] = JSON.decode!(request.body)["messages"]
      assert text_of(message) == "[notification from task:#{id}]echo finished after 0"
    end

    test "its notification during a batch is held until the results are in", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      {:ok, id, _actions} =
        BackgroundTasks.start(Pea.whereis(session), BackgroundTasks.Echo, [], tool_call_id)

      assert {:ok, "finishing"} = Pea.task_action(session, id, "finish")
      assert_receive {:pea_session, ^session, {:task_stopped, ^id, :normal}}, @turn

      source = "task:#{id}"

      assert {:executing_tools, %{queued_messages: [{:notification, ^source, _}]}} =
               :sys.get_state(Pea.whereis(session))

      send(tool, {:tool_go, tool_call_id})
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn
      assert [_ask, _asked, result, notification] = JSON.decode!(answered.body)["messages"]
      assert [%{"type" => "tool_result"}] = result["content"]
      assert text_of(notification) == "[notification from task:#{id}]echo finished after 0"
    end

    test "a crash reaches the model as a notification", %{body: body} do
      {session, id, _actions} = session_with_task(body)
      task = task_pid(session, id)

      capture_log(fn ->
        send(task, :crash)

        assert_receive {:pea_session, ^session, {:task_stopped, ^id, {%RuntimeError{}, _}}},
                       @turn
      end)

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "task:#{id}"
      assert Message.text(Message.user(entry.content)) =~ "task #{id} (echo) crashed: "
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert Pea.tasks(session) == []
    end

    test "forwards a child session's events to subscribers as they are", %{body: body} do
      {session, id, _actions} = session_with_task(body)

      event = {:pea_session, "child", {:turn_end, :stop}}
      send(task_pid(session, id), {:event, event})

      assert_receive ^event, @turn
    end

    test "output after the task stopped is dropped", %{body: body} do
      {session, id, _actions} = session_with_task(body)
      task = task_pid(session, id)

      # The task is gone from the session's books, but the session has not yet seen
      # the message the task sent on its way out.
      :sys.suspend(Pea.whereis(session))
      send(task, {:say, "last words\n"})
      assert {:ok, _summary} = BackgroundTask.action(task, "stop", %{})
      :sys.resume(Pea.whereis(session))

      assert_receive {:pea_session, ^session, {:task_output, ^id, "last words\n"}}, @turn
      assert_receive {:pea_session, ^session, {:task_stopped, ^id, :shutdown}}, @turn

      send(Pea.whereis(session), {:pea_task, id, {:log, "from the grave\n"}})
      refute_receive {:pea_session, ^session, {:task_output, ^id, _chunk}}, 100
    end

    test "an interrupt keeps every task, and the interruption names none", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, _tool}, @turn

      ids =
        for _n <- 1..2 do
          {:ok, id, _actions} =
            BackgroundTasks.start(
              Pea.whereis(session),
              BackgroundTasks.Echo,
              [reporter: self()],
              tool_call_id
            )

          id
        end

      assert :ok = Pea.interrupt(session)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{}, %Entry.Interruption{}]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert Enum.map(Pea.tasks(session), & &1.id) == ids
      refute_received {:pea_session, ^session, {:task_stopped, _id, _reason}}
      refute_received {:task_terminated, _reason}

      :ok = Pea.send(session, "carry on")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, _abandoned}, @turn
      assert_receive {:loopback_request, next}, @turn

      assert Enum.any?(
               JSON.decode!(next.body)["messages"],
               &(text_of(&1) == "[the user interrupted the turn]")
             )

      for id <- ids do
        assert {:ok, _summary} = Pea.task_action(session, id, "stop")
        assert_receive {:pea_session, ^session, {:task_stopped, ^id, :shutdown}}, @turn
      end

      assert Pea.tasks(session) == []
    end

    test "an interrupt on an idle session keeps the tasks and records nothing", %{body: body} do
      {session, id, _actions} = session_with_task(body)

      assert :ok = Pea.interrupt(session)

      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      assert [%{id: ^id}] = Pea.tasks(session)
      refute_received {:pea_session, ^session, {:task_stopped, ^id, _reason}}
      refute_received {:pea_session, ^session, {:entries, _entries}}
      refute_received {:task_terminated, _reason}
    end

    test "stopping the session stops its tasks first", %{body: body} do
      {session, id, _actions} = session_with_task(body)
      task = task_pid(session, id)
      monitor = Process.monitor(task)

      assert :ok = Pea.stop_session(session)

      assert_received {:task_terminated, :shutdown}
      assert_received {:DOWN, ^monitor, :process, ^task, :shutdown}
    end

    test "emits telemetry for its start and its stop", %{body: body} do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:pea, :session, :task, :start],
          [:pea, :session, :task, :stop]
        ])

      {session, id, _actions} = session_with_task(body)

      assert_receive {[:pea, :session, :task, :start], ^ref, _measurements, metadata}, @turn
      assert metadata == %{session_id: session, task_id: id, kind: "echo"}

      assert {:ok, _summary} = Pea.task_action(session, id, "stop")

      assert_receive {[:pea, :session, :task, :stop], ^ref, measurements, metadata}, @turn
      assert measurements.duration > 0
      assert metadata.task_id == id
      assert metadata.reason == :shutdown
    end
  end

  describe "a background task's start" do
    # `Pea.BackgroundTask.start/4` up to the child's start, driven by hand where a test
    # needs to stand between its steps. The calling process is the starter, and it never
    # delivers the task, so the task never announces itself.
    defp started(pid, opts, tool_call_id \\ nil) do
      id = BackgroundTask.new_id()
      {_state, %{tool_context: tool_context}} = :sys.get_state(pid)

      context = %BackgroundTask.Context{
        session: pid,
        session_id: tool_context.session_id,
        task_id: id,
        root: tool_context.root,
        tool_call_id: tool_call_id
      }

      supervisor = Registry.whereis({:background_tasks, context.session_id})
      child = {BackgroundTask, {BackgroundTasks.Echo, opts, context, [], self()}}
      {:ok, task} = DynamicSupervisor.start_child(supervisor, child)

      {id, task}
    end

    test "runs in the caller, and two starts list in start order", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)
      test = self()

      starter = fn n ->
        spawn_link(fn ->
          opts = [block: test, reporter: test]
          send(test, {:started, n, BackgroundTasks.start(pid, BackgroundTasks.Echo, opts, nil)})
        end)
      end

      starter.(1)
      assert_receive {:task_blocking, first}, @turn

      # The session is served while the first start waits in its init.
      assert {:idle, _data} = :sys.get_state(pid, 500)

      # The supervisor starts one child at a time, so the second waits on the first.
      starter.(2)
      refute_receive {:task_blocking, _second}, 100
      assert {:idle, _data} = :sys.get_state(pid, 500)

      send(first, :task_go)
      assert_receive {:started, 1, {:ok, first_id, _actions}}, @turn
      assert_receive {:pea_session, ^session, {:task_started, ^first_id, _info}}, @turn

      assert_receive {:task_blocking, second}, @turn
      send(second, :task_go)
      assert_receive {:started, 2, {:ok, second_id, _actions}}, @turn
      assert_receive {:pea_session, ^session, {:task_started, ^second_id, _info}}, @turn

      assert [%{id: ^first_id}, %{id: ^second_id}] = Pea.tasks(session)
    end

    test "what a task says once it is running is delivered after task_started",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      {:ok, id, _actions} =
        BackgroundTasks.start(pid, BackgroundTasks.Echo, [say: "early\n"], nil)

      assert_receive {:pea_session, ^session, first}, @turn
      assert_receive {:pea_session, ^session, second}, @turn
      assert {:task_started, ^id, %{kind: "echo", summary: "echoed 0 messages"}} = first
      assert {:task_output, ^id, "early\n"} = second
    end

    test "an interrupt while a task starts leaves the start to finish", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])
      pid = Pea.whereis(session)
      test = self()

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, _tool}, @turn

      {:ok, first_id, _actions} =
        BackgroundTasks.start(pid, BackgroundTasks.Echo, [reporter: self()], tool_call_id)

      spawn_link(fn ->
        opts = [block: test, reporter: test]

        send(
          test,
          {:started, BackgroundTasks.start(pid, BackgroundTasks.Echo, opts, tool_call_id)}
        )
      end)

      assert_receive {:task_blocking, task}, @turn
      monitor = Process.monitor(task)

      assert :ok = Pea.interrupt(session)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{}, %Entry.Interruption{}]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn

      send(task, :task_go)

      assert_receive {:started, {:ok, second_id, _actions}}, @turn
      assert_receive {:pea_session, ^session, {:task_started, ^second_id, _info}}, @turn
      assert [%{id: ^first_id}, %{id: ^second_id}] = Pea.tasks(session)
      refute_received {:DOWN, ^monitor, :process, ^task, _reason}
      refute_received {:task_terminated, _reason}
    end

    test "a caller that dies mid-start leaves nothing behind", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)
      test = self()

      caller =
        spawn(fn ->
          {id, task} = started(pid, reporter: test)
          send(test, {:child, id, task})
        end)

      monitor = Process.monitor(caller)

      assert_receive {:child, id, task}, @turn
      task_monitor = Process.monitor(task)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, @turn
      assert_receive {:task_terminated, :shutdown}, @turn

      # terminate/2 reports before the process exits.
      assert_receive {:DOWN, ^task_monitor, :process, ^task, _reason}, @turn
      _barrier = :sys.get_state(pid)
      refute_received {:pea_session, ^session, {:task_started, ^id, _info}}
      refute_received {:pea_session, ^session, {:task_stopped, ^id, _reason}}
      assert Pea.tasks(session) == []
    end

    # The child stops itself once its init returns, whether or not its name was registered
    # when the caller died.
    test "a caller killed while its child is in init leaves nothing behind", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)
      test = self()

      caller = spawn(fn -> started(pid, block: test, reporter: test) end)
      monitor = Process.monitor(caller)

      assert_receive {:task_blocking, task}, @turn
      task_monitor = Process.monitor(task)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, @turn

      send(task, :task_go)

      assert_receive {:task_terminated, :shutdown}, @turn
      assert_receive {:DOWN, ^task_monitor, :process, ^task, :shutdown}, @turn
      _barrier = :sys.get_state(pid)
      refute_received {:pea_session, ^session, {:task_started, _id, _info}}
      assert Pea.tasks(session) == []
    end

    # The session monitors a pid that is already gone, so its `:DOWN` says `:noproc`.
    # The task's own report carries the reason.
    test "a task gone before the session monitors it stops with its own reason",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      {gone, monitor} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^monitor, :process, ^gone, :normal}

      send(pid, {:pea_task, "t9", {:started, gone, %{kind: "echo", summary: "s"}}})
      send(pid, {:pea_task, "t9", {:stopped, :normal}})

      assert_receive {:pea_session, ^session, {:task_started, "t9", _info}}, @turn
      assert_receive {:pea_session, ^session, {:task_stopped, "t9", :normal}}, @turn
      _barrier = :sys.get_state(pid)
      refute_received {:pea_session, ^session, {:task_stopped, "t9", _reason}}
      refute_received {:pea_session, ^session, {:entries, _entries}}
    end

    # Delivered and announced, then gone before its start describes it.
    test "a task that crashes before it is described is recorded, then reported",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      {id, task} = started(pid, reporter: self())
      send(task, {BackgroundTask, :delivered})
      assert_receive {:pea_session, ^session, {:task_started, ^id, _info}}, @turn
      monitor = Process.monitor(task)

      capture_log(fn ->
        send(task, :crash)
        assert_receive {:DOWN, ^monitor, :process, ^task, {%RuntimeError{}, _stack}}, @turn
      end)

      assert_receive {:pea_session, ^session, {:task_stopped, ^id, {%RuntimeError{}, _stack}}},
                     @turn

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert Message.text(Message.user(entry.content)) =~ "task #{id} (echo) crashed: "
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert Pea.tasks(session) == []
    end

    test "a session that stops mid-start answers with an error, and the caller lives",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)
      test = self()

      spawn_link(fn ->
        send(
          test,
          {:started, BackgroundTasks.start(pid, BackgroundTasks.Echo, [block: test], nil)}
        )
      end)

      assert_receive {:task_blocking, task}, @turn

      # The stop waits on the supervisor, which is waiting on the init.
      spawn_link(fn ->
        :ok = Pea.stop_session(session)
        send(test, :stopped)
      end)

      refute_receive :stopped, 100
      send(task, :task_go)

      assert_receive :stopped, @turn
      assert_receive {:started, {:error, reason}}, @turn
      assert reason in [:no_session, :undescribed]
      assert await_free(session, pid) == nil
    end
  end

  describe "a subagent" do
    # The whole loop, over sockets: the parent starts a child and goes idle, the child
    # takes its turn, and its report wakes the parent, whose next request carries it.
    test "reports to its parent, and the parent's next call carries the report", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      parent = Pea.whereis(session)

      {:ok, id, actions} =
        BackgroundTasks.start(
          parent,
          BackgroundTask.Agent,
          {"write a haiku", [model: Sessions.haiku_model()]},
          "c1"
        )

      assert Enum.map(actions, &elem(&1, 0)) == ["send", "stop", "logs"]
      assert {:idle, _data} = :sys.get_state(parent)

      # The child's events come through, tagged with the child's own handle.
      assert_receive {:pea_session, child_id, {:turn_end, :stop}}, @turn
      refute child_id == session

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Notification{} = entry]}}, @turn
      assert entry.source == "task:#{id}"
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      # Both servers report to this process: the child's own request came first.
      assert_receive {:loopback_request, asked}, @turn
      assert texts(JSON.decode!(asked.body)) == ["write a haiku"]

      assert_receive {:loopback_request, woken}, @turn
      assert [message] = JSON.decode!(woken.body)["messages"]

      assert text_of(message) =~
               "[notification from task:#{id}]agent #{child_id} finished (stop):\n"

      assert text_of(message) =~ @haiku
    end

    test "is steered and stopped through manage_task, and outlives the parent's interrupt",
         ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])
      parent = Pea.whereis(session)

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, tool}, @turn

      {:ok, id, _actions} =
        BackgroundTasks.start(
          parent,
          BackgroundTask.Agent,
          {"write a haiku", [model: Sessions.haiku_model()]},
          tool_call_id
        )

      assert_receive {:pea_session, child, {:turn_end, :stop}}, @turn
      child_id = child

      context =
        Context.new(root: "/tmp", session: parent, session_id: session, tool_call_id: "c2")

      send_again = %{"task" => id, "action" => "send", "args" => %{"message" => "again"}}

      assert {:ok, "sent to agent " <> ^child_id} =
               ManageTask.execute(send_again, context)

      assert_receive {:pea_session, ^child, {:turn_end, :stop}}, @turn

      # Two reports held behind the batch, in order.
      source = "task:#{id}"

      assert {:executing_tools,
              %{queued_messages: [{:notification, ^source, _}, {:notification, ^source, _}]}} =
               :sys.get_state(parent)

      child_pid = Pea.whereis(child)
      monitor = Process.monitor(child_pid)
      assert :ok = Pea.interrupt(session, :stop)

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert [%{id: ^id, kind: "agent"}] = Pea.tasks(session)
      assert Process.alive?(child_pid)

      stop = %{"task" => id, "action" => "stop"}
      assert {:ok, "stopped " <> stopped} = ManageTask.execute(stop, context)
      assert String.starts_with?(stopped, id <> " ")

      assert_receive {:DOWN, ^monitor, :process, ^child_pid, :shutdown}, @turn
      assert_receive {:pea_session, ^session, {:task_stopped, ^id, :shutdown}}, @turn
      assert Pea.tasks(session) == []
      send(tool, {:tool_go, tool_call_id})
    end
  end

  # What the stalled generation below got as far as saying.
  @partial "Reading mix.exs"

  # A 200 that produces one text delta and then stalls, so a session reaches
  # `:streaming` with a partial answer and stays there until this test says otherwise.
  # `Pea.API.RequestTest`'s cancellation tests use the same shape, and for the same
  # reason: nothing is coming on that socket, so a cancel that waited would wait forever.
  defp stalling_script do
    frames = SSE.events(SSE.opening() ++ [SSE.text_delta(@partial)])

    [{:status, 200, SSE.headers()}, {:chunks, frames, :whole}, :hang]
  end

  # A session that will sit on the stall rather than time out of it. `config/test.exs`
  # sets the receive timeout to a second, which is short enough that a loaded machine
  # could see a request end itself before the interrupt landed — and a test that passed
  # because the socket gave up says nothing about `interrupt/1`.
  @stalled [model_opts: [receive_timeout: 30_000]]

  # A session in `:cancelling`, and the stream it is waiting on. The request process is
  # suspended before the interrupt, so the cancel it is sent sits in its mailbox and the
  # terminal event the session gets is the one the test sends — which is how a
  # generation that finished in the race is staged. A test that wants the request's own
  # ending resumes it; one that sent its own ending kills it.
  defp cancelling_session(opts \\ []) do
    {:ok, server} = LoopbackServer.start(script: stalling_script())
    session = start_session(server, @stalled ++ opts)

    :ok = Pea.send(session, "count the lines in mix.exs")
    assert_receive {:loopback_request, _request}, @turn
    assert_receive {:pea_session, ^session, {:text_delta, _index, @partial}}, @turn
    assert {:streaming, %{stream: stream}} = :sys.get_state(Pea.whereis(session))

    :ok = :sys.suspend(stream.pid)
    assert :ok = Pea.interrupt(session)
    assert {:cancelling, _data} = :sys.get_state(Pea.whereis(session))

    {session, stream}
  end

  describe "an interrupt" do
    test "mid-generation, it records what the turn got as far as and halts :aborted" do
      {:ok, server} = LoopbackServer.start(script: stalling_script())
      session = start_session(server, @stalled)

      :ok = Pea.send(session, "count the lines in mix.exs")
      assert_receive {:pea_session, ^session, {:text_delta, _index, @partial}}, @turn
      assert {:streaming, _data} = :sys.get_state(Pea.whereis(session))
      task = kept_task(session)

      started = System.monotonic_time(:millisecond)
      assert :ok = Pea.interrupt(session)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{} = partial, %Entry.Interruption{}]}},
                     @turn

      # The deltas that arrived are kept, and the stop reason says why there are no more.
      assert Message.text(partial.message) == @partial
      assert partial.message.stop_reason == :aborted

      # No error entry: someone cancelling a turn is not a fault.
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      elapsed = System.monotonic_time(:millisecond) - started

      refute_received {:pea_session, ^session, {:entries, [%Entry.Error{} | _rest]}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      assert_kept(session, task)

      # And promptly, which is why the session cancels the request rather than only
      # stopping its own listening: the HTTP child is blocked inside Finch with no chunk
      # coming, so a session that waited would sit in `:streaming` for the 30 seconds
      # `@stalled` allows.
      assert elapsed < 500, "the interrupt took #{elapsed}ms"
    end

    # The one thing a cancel cannot prevent: a generation that finished in the race.
    # Its terminal event says `:tool_use`, and the session must not start the batch.
    test "a tool_use that finished in the race ends the turn without running anything" do
      {session, stream} = cancelling_session()

      calls = [Content.tool_call("c1", "get_weather", %{"city" => "Melbourne"})]
      finished = Message.assistant(calls, stop_reason: :tool_use)
      send(Pea.whereis(session), {:pea, stream.ref, {:message_end, :tool_use, finished}})

      assert_receive {:pea_session, ^session,
                      {:entries,
                       [
                         %Entry.AssistantMessage{} = message,
                         %Entry.ToolResult{} = result,
                         %Entry.Interruption{}
                       ]}},
                     @turn

      # Recorded as what arrived, and answered because nothing is going to run it.
      assert message.message.stop_reason == :tool_use
      assert result.error?
      assert result.tool_call_id == "c1"

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      refute_received {:pea_session, ^session, {:tool_output, _id, _chunk}}
      refute_received {:loopback_request, _second}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))

      Process.exit(stream.pid, :kill)
    end

    # A failure the policy would retry, arriving after the user said stop, is not retried.
    test "a retryable failure after the stop ends the turn without a retry" do
      {session, stream} = cancelling_session(@retry)

      error = Error.new(:http, status: 500, message: "busy")
      failed = Message.assistant([], stop_reason: :error, error: error)
      send(Pea.whereis(session), {:pea, stream.ref, {:error, :http, failed, error}})

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{} = message, %Entry.Interruption{}]}},
                     @turn

      assert message.message.stop_reason == :error

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      refute_received {:pea_session, ^session, {:retrying, _attempt, _wait}}
      refute_received {:pea_session, ^session, {:entries, [%Entry.Error{} | _rest]}}
      refute_received {:loopback_request, _second}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))

      Process.exit(stream.pid, :kill)
    end

    test "a second interrupt while cancelling is a no-op" do
      {session, stream} = cancelling_session()
      task = kept_task(session)

      assert :ok = Pea.interrupt(session)
      assert {:cancelling, _data} = :sys.get_state(Pea.whereis(session))

      # The request hears the one cancel and ends the stream `:aborted`.
      :sys.resume(stream.pid)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{} = partial, %Entry.Interruption{}]}},
                     @turn

      assert partial.message.stop_reason == :aborted
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _again}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      assert_kept(session, task)
    end

    test "mid-batch, it kills the calls and answers every one of them", %{body: body} do
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, tool}, @turn
      monitor = Process.monitor(tool)

      assert :ok = Pea.interrupt(session)

      # The call itself dies, rather than finishing into a session that has moved on:
      # `Pea.Tool.Runner` runs the batch under a supervisor linked to the task.
      assert_receive {:DOWN, ^monitor, :process, ^tool, _died}, @turn
      refute_received {:tool_finished, ^tool_call_id}

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{} = result, %Entry.Interruption{}]}},
                     @turn

      # Answered rather than left outstanding, because a `tool_use` block no result
      # answers is a request every provider rejects — so the next turn can be sent.
      assert result.error?
      assert result.tool_call_id == tool_call_id

      assert result.content == [
               Pea.Content.text(
                 "get_weather: the user interrupted the turn before this call answered"
               )
             ]

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    # The whole point of `Pea.Tool.Bash` trapping exits, one layer up. `Task.shutdown/2`
    # kills the batch, its supervisor shuts the call down with a trappable signal, and the
    # tool kills the process group — so an abandoned turn does not leave a shell running
    # with nobody reading its output. The grandchild's file is the assertion, as it is in
    # the tool's own timeout tests.
    @tag :tmp_dir
    test "mid-batch, it takes a running command with it", %{body: body, tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      marker = Path.join(root, "grandchild.txt")

      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(
              asks_for_bash("bash -c 'sleep 1; echo alive > grandchild.txt' &\nwait")
            ),
            LoopbackServer.sse(body)
          ]
        )

      session = start_session(server, tools: [Pea.Tool.Bash], root: root)

      :ok = Pea.send(session, "run it")

      # The batch starts on the effect that follows this entry, so what is waited for is
      # the call being recorded and then the port having had time to spawn.
      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{message: %{stop_reason: :tool_use}}]}},
                     @turn

      Process.sleep(200)

      assert :ok = Pea.interrupt(session)

      # The batch was what got interrupted, not the generation before it — otherwise the
      # command below was never running and the file proves nothing.
      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{} = result, %Entry.Interruption{}]}},
                     @turn

      assert [%Pea.Content.Text{text: text}] = result.content
      assert text =~ "the user interrupted the turn"
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn

      # Past when the grandchild would have written, had anything survived.
      Process.sleep(1_500)

      refute File.exists?(marker)
    end

    test "mid-compaction, the summary is abandoned" do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 6))

      {:ok, server} =
        LoopbackServer.start(scripts: [LoopbackServer.sse(overflowed()), stalling_script()])

      session =
        start_session(
          server,
          @stalled ++
            [
              session_id: session_id,
              storage: storage,
              compactor: Pea.Compactor.Summary
            ]
        )

      :ok = Pea.send(session, "and now?")

      assert_receive {:loopback_request, _refused}, @turn
      assert_receive {:loopback_request, _summarising}, @turn
      assert {:compacting, _data} = :sys.get_state(Pea.whereis(session))
      task = kept_task(session)

      assert :ok = Pea.interrupt(session)

      # A compaction that left no entry is a compaction that did not happen, which is
      # the same answer a strategy that returned its input gets.
      assert_receive {:pea_session, ^session, {:entries, [%Entry.Interruption{}]}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      refute_received {:pea_session, ^session, {:entries, [%Entry.Compaction{} | _rest]}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      assert_kept(session, task)
    end

    test "a crashed session takes its compaction with it" do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 6))

      {:ok, server} =
        LoopbackServer.start(scripts: [LoopbackServer.sse(overflowed()), stalling_script()])

      session =
        start_session(
          server,
          @stalled ++
            [
              session_id: session_id,
              storage: storage,
              compactor: Pea.Compactor.Summary
            ]
        )

      :ok = Pea.send(session, "and now?")

      assert_receive {:loopback_request, _refused}, @turn
      assert_receive {:loopback_request, _summarising}, @turn
      pid = Pea.whereis(session)
      assert {:compacting, %{foreground_task: %Task{pid: compaction}}} = :sys.get_state(pid)

      kill_session(pid)

      refute Process.alive?(compaction)
    end

    test "an idle session is left alone, and still answers", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      # Twice, because it is idempotent: a caller that cannot see the state either has to
      # be able to ask twice or has to be given a state to check first. A stop on an idle
      # session has nothing to drop, and is as harmless.
      assert :ok = Pea.interrupt(session)
      assert :ok = Pea.interrupt(session)
      assert :ok = Pea.interrupt(session, :stop)
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      refute_received {:pea_session, ^session, _event}

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "a session that is not running says so" do
      assert Pea.interrupt("no-such-session") == {:error, :not_found}
    end

    # Refused where the caller is, not in a cast the session would crash on.
    test "a reason that is not :steer or :stop is refused" do
      assert_raise ArgumentError, ~r/must be :steer or :stop/, fn ->
        Pea.interrupt("no-such-session", :pause)
      end
    end

    # The difference between the two reasons is what happens after the halt. A steer
    # hands the held message to the next turn, which "interrupt then send" below proves.
    # A stop drops it, and the proof is the state the session is in the moment the halt
    # is out: `release/1` starts the next turn with a `:next_event`, which runs ahead of
    # the `:sys` message, so an `:idle` answer here means no turn started.
    test "mid-generation, a stop drops the held message and the session stays idle" do
      {:ok, server} = LoopbackServer.start(script: stalling_script())
      session = start_session(server, @stalled)

      :ok = Pea.send(session, "count the lines in mix.exs")
      assert_receive {:loopback_request, _abandoned}, @turn
      assert_receive {:pea_session, ^session, {:text_delta, _index, @partial}}, @turn

      :ok = Pea.send(session, "never mind")
      assert {:streaming, %{queued_messages: [_held]}} = :sys.get_state(Pea.whereis(session))

      assert :ok = Pea.interrupt(session, :stop)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{}, %Entry.Interruption{}]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert {:idle, %{queued_messages: []}} = :sys.get_state(Pea.whereis(session))
      refute_received {:loopback_request, _next}
    end

    test "mid-batch, a stop drops the held message and the session stays idle", ctx do
      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, _tool_call_id, _tool}, @turn
      assert_receive {:loopback_request, _abandoned}, @turn

      :ok = Pea.send(session, "never mind")

      assert {:executing_tools, %{queued_messages: [_held]}} =
               :sys.get_state(Pea.whereis(session))

      assert :ok = Pea.interrupt(session, :stop)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{}, %Entry.Interruption{}]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert {:idle, %{queued_messages: []}} = :sys.get_state(Pea.whereis(session))
      refute_received {:loopback_request, _next}
    end

    # A stop after a steer, while the cancel is still in flight. The second interrupt is
    # otherwise a no-op in `:cancelling`, but the buffer is still settled, so what the
    # steer was keeping is gone by the time the halt reads it.
    test "while cancelling, a stop drops what the steer was keeping" do
      {session, stream} = cancelling_session()

      :ok = Pea.send(session, "never mind")
      assert {:cancelling, %{queued_messages: [_held]}} = :sys.get_state(Pea.whereis(session))

      assert :ok = Pea.interrupt(session, :stop)
      assert {:cancelling, %{queued_messages: []}} = :sys.get_state(Pea.whereis(session))

      :sys.resume(stream.pid)

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert {:idle, %{queued_messages: []}} = :sys.get_state(Pea.whereis(session))
      refute_received {:loopback_request, _next}
    end

    # The pair a hard steer is: interrupt, then send. Interrupting a *batch* rather than
    # a generation here, because the request the next turn makes is then the proof the
    # synthesized result was needed: a `tool_use` block nothing answered would be a 400.
    test "interrupt then send starts the turn the caller wanted", %{body: body} do
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, _tool}, @turn

      :ok = Pea.interrupt(session)
      :ok = Pea.send(session, "never mind, write a haiku")

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, _abandoned}, @turn
      assert_receive {:loopback_request, next}, @turn
      next = JSON.decode!(next.body)

      # Three user messages in a row, which is what the marker being an entry of its own
      # costs and what the Messages wire accepts: `Pea.API.Messages.Body` sends the
      # history as it is.
      assert Enum.map(next["messages"], & &1["role"]) ==
               ["user", "assistant", "user", "user", "user"]

      # The cancelled call is answered, the marker follows it, and the held message is
      # last: the whole of what happened, in the order it happened.
      assert [_ask, _asked, answered, marker, held] = next["messages"]
      assert [%{"type" => "tool_result"} = sent] = answered["content"]
      assert sent["tool_use_id"] == tool_call_id
      assert sent["is_error"] == true

      assert marker["content"] == [
               %{"type" => "text", "text" => "[the user interrupted the turn]"}
             ]

      assert held["content"] == [%{"type" => "text", "text" => "never mind, write a haiku"}]

      assert {:idle, data} = :sys.get_state(Pea.whereis(session))
      assert data.queued_messages == []
    end
  end

  describe "a generation that fails" do
    test "records the failure and returns to idle" do
      # The server refuses the request, so the generation produced nothing: the error
      # becomes an empty assistant message carrying it, which is the one shape the core
      # reads a failed generation from.
      {:ok, server} = LoopbackServer.start(script: refused())
      session = start_session(server)

      :ok = Pea.send(session, "hi")

      assert_receive {:pea_session, ^session, {:entries, [%Entry.UserMessage{}]}}

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{}, %Entry.Error{} = failure]}},
                     @turn

      assert %Error{type: :http, status: 401, provider_code: "authentication_error"} =
               failure.error

      assert failure.phase == "call_model"

      assert_receive {:pea_session, ^session, {:turn_end, {:error, %Error{}}}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "a request process that dies without terminating the stream is a failed turn" do
      # The stray `:DOWN` a subscriber has to handle, in the one case where it means
      # something: a request that died has no way to send its own terminal event, so
      # the monitor is the only report of it.
      {:ok, server} = LoopbackServer.start(script: [{:status, 200, SSE.headers()}, :hang])
      # A crash is a retryable failure. Retries are off here so this test can go on
      # documenting the halt; the retry is checked below.
      session = start_session(server, retry: [max_retries: 0])

      :ok = Pea.send(session, "hi")
      assert_receive {:loopback_request, _request}, @turn

      assert {:streaming, data} = :sys.get_state(Pea.whereis(session))
      Process.exit(data.stream.pid, :kill)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.AssistantMessage{}, %Entry.Error{} = failure]}}

      assert %Error{type: :crash} = failure.error
      assert_receive {:pea_session, ^session, {:turn_end, {:error, %Error{}}}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end
  end

  describe "a generation that is retried" do
    test "a stream that ends before its stop reason is retried", %{body: body} do
      cut_short = SSE.events(SSE.opening() ++ [SSE.text_delta("cut sh")])

      {:ok, server} =
        LoopbackServer.start(scripts: [LoopbackServer.sse(cut_short), LoopbackServer.sse(body)])

      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert {:error, :error, _partial, %Error{type: :truncated}} =
               Enum.find(events, &match?({:error, _kind, _partial, _error}, &1))

      assert {:retrying, 1, 10} in events
      assert List.last(events) == {:turn_end, :stop}
    end

    test "a call that sends no content times out and is retried", %{body: body} do
      ping = SSE.event(%{"type" => "ping"})
      pings = List.duplicate([{:sleep, 20}, {:chunks, ping, :whole}], 50)
      stalled = [{:status, 200, SSE.headers()} | List.flatten(pings)] ++ [:hang]

      {:ok, server} = LoopbackServer.start(scripts: [stalled, LoopbackServer.sse(body)])
      session = start_session(server, @retry ++ [model_opts: [content_timeout: 100]])

      :ok = Pea.send(session, "hi")
      assert [:turn_start | events] = drain(session)

      assert {:error, :error, _partial, %Error{type: :timeout}} = Enum.at(events, 1)
      assert {:retrying, 1, 10} = Enum.at(events, 2)
      assert List.last(events) == {:turn_end, :stop}
    end

    test "a failure the policy accepts is followed by another call, and the turn finishes",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(scripts: [server_error(), LoopbackServer.sse(body)])
      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      assert [:turn_start | events] = drain(session)

      # The stream's own terminal event is forwarded as every stream event is, then the
      # wait: the policy's first, which is the base with no jitter to blur it. Nothing
      # is recorded in between — a retried failure is not part of the conversation.
      assert [
               {:entries, [%Entry.UserMessage{}]},
               {:error, :error, %Message.Assistant{} = failed, %Error{} = failure},
               {:retrying, 1, 10} | rest
             ] = events

      assert failed.stop_reason == :error
      assert %Error{type: :server_error, status: 500, provider_code: "server_error"} = failure
      assert List.last(events) == {:turn_end, :stop}
      refute Enum.any?(events, &match?({:entries, [_message, %Entry.Error{}]}, &1))

      assert [answer] =
               for(
                 {:entries, [%Entry.AssistantMessage{message: %{stop_reason: :stop}} = e]} <-
                   rest,
                 do: e
               )

      assert Message.text(answer.message) == @haiku

      # Two connections for one send, and the second carries the history that failed
      # and nothing of the failure.
      assert_receive {:loopback_request, _first}, @turn
      assert_receive {:loopback_request, second}, @turn
      refute_received {:loopback_request, _third}
      assert texts(JSON.decode!(second.body)) == ["hi"]

      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "the wait doubles with each failure in a row, up to the cap", %{body: body} do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [server_error(), server_error(), server_error(), LoopbackServer.sse(body)]
        )

      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert for({:retrying, attempt, wait} <- events, do: {attempt, wait}) ==
               [{1, 10}, {2, 20}, {3, 20}]

      assert List.last(events) == {:turn_end, :stop}

      for _request <- 1..4, do: assert_receive({:loopback_request, _request}, @turn)
      refute_received {:loopback_request, _fifth}
    end

    test "a retry-after the provider sent is the wait", %{body: body} do
      throttled =
        LoopbackServer.error(
          429,
          ~s({"error":{"type":"rate_limit_error","message":"slow down"}}),
          headers: [{"retry-after", "0"}]
        )

      {:ok, server} = LoopbackServer.start(scripts: [throttled, LoopbackServer.sse(body)])
      # A base the test could not wait out, so the zero the header asks for is what shows.
      session = start_session(server, retry: [base_ms: 60_000, jitter: 0])

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert {:retrying, 1, 0} in events
      assert List.last(events) == {:turn_end, :stop}
    end

    test "the run stops at the cap, and the turn ends on the last error" do
      {:ok, server} = LoopbackServer.start(script: server_error())
      session = start_session(server, retry: [max_retries: 2, base_ms: 10, max_ms: 20, jitter: 0])

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert for({:retrying, attempt, _wait} <- events, do: attempt) == [1, 2]
      assert {:turn_end, {:error, %Error{type: :server_error, status: 500}}} = List.last(events)

      # The failure that ended the run is the one the log records, and the only one.
      assert Enum.count(events, &match?({:entries, [_message, %Entry.Error{}]}, &1)) == 1

      # One call, then the two retries, and not one more.
      for _request <- 1..3, do: assert_receive({:loopback_request, _request}, @turn)
      refute_received {:loopback_request, _fourth}

      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "retries turned off halt on the first failure" do
      {:ok, server} = LoopbackServer.start(script: server_error())
      session = start_session(server, retry: [max_retries: 0])

      :ok = Pea.send(session, "hi")
      events = drain(session)

      refute Enum.any?(events, &match?({:retrying, _attempt, _wait}, &1))
      assert {:turn_end, {:error, %Error{status: 500}}} = List.last(events)

      assert_receive {:loopback_request, _only}, @turn
      refute_received {:loopback_request, _second}
    end

    test "a request process that dies is called again", %{body: body} do
      {:ok, server} =
        LoopbackServer.start(
          scripts: [[{:status, 200, SSE.headers()}, :hang], LoopbackServer.sse(body)]
        )

      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      assert_receive {:loopback_request, _request}, @turn

      assert {:streaming, data} = :sys.get_state(Pea.whereis(session))
      Process.exit(data.stream.pid, :kill)

      assert_receive {:pea_session, ^session, {:retrying, 1, 10}}
      refute_received {:pea_session, ^session, {:entries, [_message, %Entry.Error{}]}}
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "an interrupt during the wait ends the turn, and no call goes out", %{body: body} do
      {:ok, server} = LoopbackServer.start(scripts: [server_error(), LoopbackServer.sse(body)])
      # A wait the test will not sit through: the interrupt is what has to end it.
      session = start_session(server, retry: [base_ms: 5_000, jitter: 0])

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:retrying, 1, 5_000}}, @turn
      assert {:backing_off, _data} = :sys.get_state(Pea.whereis(session))
      assert_receive {:loopback_request, _first}, @turn
      task = kept_task(session)

      :ok = Pea.interrupt(session)

      assert_receive {:pea_session, ^session, {:entries, [%Entry.Interruption{}]}}
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}
      refute_received {:loopback_request, _second}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      assert_kept(session, task)

      # The session is usable, and the interruption ended the run of failures: the
      # next turn's first failure would count as its first.
      :ok = Pea.send(session, "again")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, second}, @turn
      assert List.last(texts(JSON.decode!(second.body))) == "again"
    end

    test "a message sent during the wait ends the wait, and the next call carries it",
         %{body: body} do
      {:ok, server} = LoopbackServer.start(scripts: [server_error(), LoopbackServer.sse(body)])
      # A wait the test will not sit through: the message is what has to end it.
      session = start_session(server, retry: [base_ms: 5_000, jitter: 0])

      :ok = Pea.send(session, "first")
      assert_receive {:pea_session, ^session, {:retrying, 1, 5_000}}, @turn
      assert_receive {:loopback_request, _failed}, @turn

      :ok = Pea.send(session, "second")

      # One turn, not two: the message joins the turn in flight.
      assert_receive {:pea_session, ^session, {:entries, [%Entry.UserMessage{}]}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _other}}

      assert_receive {:loopback_request, next}, @turn
      refute_received {:loopback_request, _third}
      assert texts(JSON.decode!(next.body)) == ["first", "second"]
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
    end

    test "a message held during the failed call goes out with one sent in the wait",
         %{body: body} do
      # The failure is delayed so there is a moment to send while it streams.
      {:ok, server} =
        LoopbackServer.start(
          scripts: [[{:sleep, 300} | server_error()], LoopbackServer.sse(body)]
        )

      session = start_session(server, retry: [base_ms: 5_000, jitter: 0])

      :ok = Pea.send(session, "first")
      assert_receive {:loopback_request, _failed}, @turn
      :ok = Pea.send(session, "held")

      assert_receive {:pea_session, ^session, {:retrying, 1, 5_000}}, @turn
      :ok = Pea.send(session, "second")

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, next}, @turn
      assert texts(JSON.decode!(next.body)) == ["first", "held", "second"]
    end

    # The count lives in the process and nowhere else. A session brought back from its
    # store has no memory of the failures that ended its last turn: `:resume` on an
    # error leaf calls again, and that call's first failure is attempt one.
    test "a session restarted after its retries ran out starts the count again" do
      {:ok, server} = LoopbackServer.start(script: server_error())

      session =
        start_session(server,
          storage: store(),
          retry: [max_retries: 1, base_ms: 10, jitter: 0],
          supervised: true
        )

      :ok = Pea.send(session, "hi")
      events = drain(session)

      assert for({:retrying, attempt, _wait} <- events, do: attempt) == [1]
      assert {:turn_end, {:error, %Error{status: 500}}} = List.last(events)
      assert_receive {:loopback_request, _first}, @turn
      assert_receive {:loopback_request, _second}, @turn

      pid = Pea.whereis(session)
      kill_session(pid)
      assert restarted = await_restart(session, pid)
      refute restarted == pid

      # No `Pea.send/2`: the error leaf is a call to make again, and it fails again.
      assert_receive {:pea_session, ^session, {:retrying, 1, 10}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, {:error, %Error{status: 500}}}}, @turn
      assert_receive {:loopback_request, _third}, @turn
      assert_receive {:loopback_request, _fourth}, @turn
      refute_received {:loopback_request, _fifth}
    end
  end

  describe "a session that compacts" do
    # 6.3's check, over a socket: the provider refuses the history, the session
    # summarises it in a task of its own, and the turn that was interrupted finishes
    # against the shorter history. Three requests for one `Pea.send/3`.
    test "an overflow is summarised, and the turn it interrupted completes", ctx do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 6))

      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(overflowed()),
            LoopbackServer.sse(SSE.text_response(@summary)),
            LoopbackServer.sse(ctx.body)
          ]
        )

      session =
        start_session(server,
          session_id: session_id,
          storage: storage,
          compactor: Pea.Compactor.Summary
        )

      :ok = Pea.send(session, "and now?")
      events = drain(session)

      # The whole history becomes one entry, and the entry is what a subscriber is
      # told.
      assert [compaction] = for({:entries, [%Entry.Compaction{} = e]} <- events, do: e)

      # The message is the strategy's own, preamble and all — the fold puts nothing in
      # front of it — and the name is the module the session was started with.
      assert compaction.summary == Summary.preamble() <> "\n\n" <> @summary
      assert compaction.strategy == "summary"

      # Both generations are recorded — the refused one is history, and dropping it
      # from the next request is `Pea.Session.drop_unsendable/1`'s job, not a matter
      # of never having stored it.
      assert [refused, answer] = for({:entries, [%Entry.AssistantMessage{} = e]} <- events, do: e)
      assert refused.message.stop_reason == :context_overflow
      assert answer.message.stop_reason == :stop
      assert Message.text(answer.message) == @haiku
      assert List.last(events) == {:turn_end, :stop}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))

      assert_receive {:loopback_request, _refused}, @turn
      assert_receive {:loopback_request, summarising}, @turn
      assert_receive {:loopback_request, retry}, @turn

      # The summarising call is the strategy's, not the session's: its own
      # instructions, its own ceiling, and the whole history, the new message included.
      summarising = JSON.decode!(summarising.body)

      assert summarising["max_tokens"] == 16_000
      assert summarising["system"] =~ "handoff summary"
      assert texts(summarising) |> Enum.any?(&(&1 =~ "ask 1"))
      assert texts(summarising) |> Enum.any?(&(&1 =~ "ask 6"))
      assert texts(summarising) |> Enum.any?(&(&1 =~ "and now?"))

      # And the retry is the summary alone.
      retry = JSON.decode!(retry.body)

      refute texts(retry) |> Enum.any?(&(&1 =~ "ask 1"))
      refute texts(retry) |> Enum.any?(&(&1 =~ "ask 6"))
      assert texts(retry) |> Enum.any?(&(&1 =~ @summary))
    end

    # A summarising call that fails is an error entry in the log, in its own phase, and
    # the turn ends on the strategy's error rather than the overflow that led to it.
    test "a summarising call that fails halts the turn it was compacting for" do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 6))

      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(overflowed()),
            LoopbackServer.error(
              400,
              ~s({"error":{"type":"invalid_request_error","message":"nope"}})
            )
          ]
        )

      session =
        start_session(server,
          session_id: session_id,
          storage: storage,
          compactor: Pea.Compactor.Summary
        )

      :ok = Pea.send(session, "and now?")
      events = drain(session)

      assert [failure] = for({:entries, [%Entry.Error{} = e]} <- events, do: e)
      assert failure.phase == "compact"

      assert %Error{
               type: :http,
               status: 400,
               provider_code: "invalid_request_error"
             } = failure.error

      # The turn ends on the strategy's failure, and no third request goes out.
      assert List.last(events) == {:turn_end, {:error, failure.error}}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))

      assert_receive {:loopback_request, _refused}, @turn
      assert_receive {:loopback_request, _summarising}, @turn
      refute_received {:loopback_request, _third}
    end

    # The `:noop`, over a socket: the strategy was asked, found nothing, and the request
    # went out as it would have without a compactor.
    test "a strategy with nothing to remove lets the call go out", ctx do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 2))

      {:ok, server} = LoopbackServer.start(body: ctx.body)

      session =
        start_session(server,
          session_id: session_id,
          storage: storage,
          compactor: NothingToRemove
        )

      :ok = Pea.send(session, "and now?")
      events = drain(session)

      assert List.last(events) == {:turn_end, :stop}
      refute Enum.any?(events, &match?({:entries, [%Entry.Error{}]}, &1))
      refute Enum.any?(events, &match?({:entries, [%Entry.Compaction{}]}, &1))
      assert_receive {:loopback_request, _request}, @turn
    end

    # A compacting task that died is a failed compaction with no result to read, and
    # the session writes the one `Pea.API` would have: a `:crash`, exit reason in
    # `:detail`. The turn ends on it and no request goes out.
    # Before a call, a crash is recorded and the call goes out.
    test "a strategy that raises is recorded as a :crash and the turn carries on" do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 2))

      {:ok, server} = LoopbackServer.start(body: SSE.text_response("ok"))

      session =
        start_session(server, session_id: session_id, storage: storage, compactor: Raising)

      events =
        capture_log(fn ->
          :ok = Pea.send(session, "and now?")
          send(self(), {:events, drain(session)})
        end)
        |> then(fn _log ->
          receive do
            {:events, events} -> events
          end
        end)

      assert [failure] = for({:entries, [%Entry.Error{} = e]} <- events, do: e)
      assert failure.phase == "compact"
      assert %Error{type: :crash, detail: %{reason: {%RuntimeError{}, _stack}}} = failure.error
      assert List.last(events) == {:turn_end, :stop}
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))

      assert_received {:loopback_request, _request}
    end

    # A strategy that needs no model: two requests for the turn where the summarising
    # one took three. The strategy is `Pea.Compactor.SpillToFile`, so what replaces the
    # history is a note naming a file, and the file is the history.
    @tag :tmp_dir
    test "a compactor with no call of its own spends no request on compacting", ctx do
      session_id = compacting_session_id()
      storage = store()
      :ok = seed(storage, exchanges(session_id, 6))

      {:ok, server} =
        LoopbackServer.start(
          scripts: [
            LoopbackServer.sse(overflowed()),
            LoopbackServer.sse(ctx.body)
          ]
        )

      session =
        start_session(server,
          session_id: session_id,
          storage: storage,
          compactor: {Pea.Compactor.SpillToFile, dir: ctx.tmp_dir},
          env: {Pea.Test.Env, test: self()}
        )

      :ok = Pea.send(session, "and now?")
      events = drain(session)

      assert [compaction] = for({:entries, [%Entry.Compaction{} = e]} <- events, do: e)
      assert compaction.strategy == "spill_to_file"
      assert compaction.usage == nil
      assert compaction.summary =~ ".jsonl"
      assert List.last(events) == {:turn_end, :stop}

      # The history as a log of its own, read back through the module that writes the
      # session's: it starts at the first exchange and holds the new message.
      assert [file] = File.ls!(ctx.tmp_dir)
      path = Path.join(ctx.tmp_dir, file)
      assert_received {:env_write, ^path}
      assert {:ok, spilled} = Recorder.read(path)
      assert hd(spilled).seq == 0
      assert Enum.all?(spilled, &(&1.seq < compaction.seq))

      assert Enum.any?(
               spilled,
               &match?(%Entry.UserMessage{message: %{content: [%{text: "and now?"}]}}, &1)
             )

      assert_receive {:loopback_request, _refused}, @turn
      assert_receive {:loopback_request, retry}, @turn
      refute_received {:loopback_request, _third}

      # The note is the whole retry.
      retry = JSON.decode!(retry.body)

      assert texts(retry) == [compaction.summary]
    end
  end

  describe "telemetry" do
    # `:telemetry_test.attach_event_handlers/2` forwards each event to this process, and
    # the ref it returns is what pins a message to this test's handler.
    # `Pea.Runtime.Telemetry` pins each payload on its own; here the events have to come
    # out of a real turn.
    @turn_events [[:pea, :session, :turn, :start], [:pea, :session, :turn, :stop]]

    test "spans a turn, from the message that started it to the halt", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @turn_events)

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)

      :ok = Pea.send(session, "hi")

      assert_receive {[:pea, :session, :turn, :start], ^ref, _measurements, started}, @turn
      assert started == %{session_id: session}

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {[:pea, :session, :turn, :stop], ^ref, measurements, metadata}, @turn

      assert metadata == %{session_id: session, reason: :stop}

      # A real generation over a real socket, so the span covers it rather than being
      # two calls next to each other: this is the assertion a `nil` start would fail.
      assert measurements.duration > 0
    end

    @call_events [[:pea, :session, :call, :start], [:pea, :session, :call, :stop]]

    test "spans a model call, with how it ended", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @call_events)

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {[:pea, :session, :call, :start], ^ref, _m, started}

      assert started == %{
               session_id: session,
               model: "pea-probe-2",
               provider: Pea.API.LocalMessages,
               attempt: 1
             }

      assert_receive {[:pea, :session, :call, :stop], ^ref, measurements, stopped}
      assert %{attempt: 1, stop_reason: :stop, error: nil} = stopped
      assert measurements.duration > 0
      refute_received {[:pea, :session, :call, _], ^ref, _m, _md}
    end

    test "a span for each attempt of a retried call", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @call_events)

      {:ok, server} =
        LoopbackServer.start(scripts: [server_error(), LoopbackServer.sse(ctx.body)])

      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {[:pea, :session, :call, :start], ^ref, _m, %{attempt: 1}}
      assert_receive {[:pea, :session, :call, :stop], ^ref, _m, failed}
      assert %{attempt: 1, stop_reason: :error, error: %Error{type: :server_error}} = failed
      assert_receive {[:pea, :session, :call, :start], ^ref, _m, %{attempt: 2}}
      assert_receive {[:pea, :session, :call, :stop], ^ref, _m, %{attempt: 2, stop_reason: :stop}}
    end

    test "a call whose request dies stops with the crash" do
      ref = :telemetry_test.attach_event_handlers(self(), @call_events)

      {:ok, server} = LoopbackServer.start(script: [{:status, 200, SSE.headers()}, :hang])
      session = start_session(server, retry: [max_retries: 0])

      :ok = Pea.send(session, "hi")
      assert_receive {:loopback_request, _request}, @turn

      assert {:streaming, data} = :sys.get_state(Pea.whereis(session))
      Process.exit(data.stream.pid, :kill)

      assert_receive {:pea_session, ^session, {:turn_end, {:error, %Error{}}}}, @turn
      assert_receive {[:pea, :session, :call, :stop], ^ref, _m, stopped}
      assert %{stop_reason: :error, error: %Error{type: :crash}} = stopped
    end

    test "an interrupted call stops as aborted" do
      ref = :telemetry_test.attach_event_handlers(self(), @call_events)

      {:ok, server} = LoopbackServer.start(script: [{:status, 200, SSE.headers()}, :hang])
      session = start_session(server)

      :ok = Pea.send(session, "hi")
      assert_receive {:loopback_request, _request}, @turn
      assert_receive {[:pea, :session, :call, :start], ^ref, _m, _md}

      :ok = Pea.interrupt(session, :stop)

      assert_receive {[:pea, :session, :call, :stop], ^ref, _m, %{stop_reason: :aborted}}, @turn
    end

    test "a turn each, in order, when messages were held", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @turn_events)

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)

      :ok = Pea.send(session, "first")
      :ok = Pea.send(session, "second")

      for _turn <- 1..2 do
        assert_receive {[:pea, :session, :turn, :start], ^ref, _m, _md}, @turn
        assert_receive {[:pea, :session, :turn, :stop], ^ref, _m, _md}, @turn
      end

      # The released message opens a span of its own rather than extending the first:
      # a stop with no start after it is what a leaked `turn` would look like.
      refute_received {[:pea, :session, :turn, _], ^ref, _m, _md}
    end

    test "a failed turn stops with the error it failed with" do
      ref = :telemetry_test.attach_event_handlers(self(), @turn_events)

      # The server refuses the request, so the turn ends in an error — a stop is emitted
      # for every way a turn can end, not only the ordinary one.
      {:ok, server} = LoopbackServer.start(script: refused())
      session = start_session(server)

      :ok = Pea.send(session, "hi")

      assert_receive {[:pea, :session, :turn, :stop], ^ref, _measurements, metadata}, @turn
      assert metadata.session_id == session
      assert {:error, %Error{type: :http, status: 401}} = metadata.reason
    end

    test "a retried turn is one span, with the retry reported inside it", ctx do
      ref =
        :telemetry_test.attach_event_handlers(
          self(),
          @turn_events ++ [[:pea, :session, :call, :retried]]
        )

      {:ok, server} =
        LoopbackServer.start(scripts: [server_error(), LoopbackServer.sse(ctx.body)])

      session = start_session(server, @retry)

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {[:pea, :session, :turn, :start], ^ref, _m, _md}
      assert_receive {[:pea, :session, :call, :retried], ^ref, measurements, metadata}
      assert measurements == %{attempt: 1, delay_ms: 10}
      assert metadata.session_id == session
      assert %Error{type: :server_error, status: 500} = metadata.error
      assert_receive {[:pea, :session, :turn, :stop], ^ref, _m, %{reason: :stop}}

      # The wait did not open a span of its own.
      refute_received {[:pea, :session, :turn, _], ^ref, _m, _md}
    end

    test "one span for one turn, and none for the boot that found nothing owed", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @turn_events)

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: store())

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {[:pea, :session, :turn, :start], ^ref, _m, _md}, @turn
      assert_receive {[:pea, :session, :turn, :stop], ^ref, _m, _md}, @turn

      # The session resumed an empty log on the way up, which owes nothing — and a clock
      # started for it would be a span nothing ever stops. Pinned to this session's id,
      # because the handler is attached for every session in the node.
      refute_received {[:pea, :session, :turn, _], ^ref, _m, %{session_id: ^session}}
    end

    test "spans the turn a resumed log left unfinished", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), @turn_events)
      storage = store()
      session_id = Pea.Session.new_id()

      # A message and no answer: the log a session that died between recording a message
      # and finishing its generation leaves behind.
      :ok =
        Storage.append(storage, [stored_entry(session_id, "e1")])

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage, session_id: session_id)

      # Nothing was sent here. The turn is the one the log says was never answered, and
      # it is timed from the boot that found it — 5.3 named this as the second way a turn
      # can begin, which is why the clock is in the data and not in a `:telemetry.span/3`.
      assert_receive {[:pea, :session, :turn, :start], ^ref, _m, started}, @turn
      assert started == %{session_id: session}

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {[:pea, :session, :turn, :stop], ^ref, measurements, _md}, @turn
      assert measurements.duration > 0
    end

    test "reports a tool run that died, and the calls it left unanswered", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), [[:pea, :session, :tools, :died]])

      session = weather_session(ctx.body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      assert_receive {:tool_started, tool_call_id, _tool}, @turn
      assert {:executing_tools, data} = :sys.get_state(Pea.whereis(session))
      kill_batch(data.foreground_task)

      assert_receive {[:pea, :session, :tools, :died], ^ref, measurements, metadata}, @turn

      assert measurements == %{calls: 1}
      assert metadata.session_id == session
      assert metadata.reason == :killed
      assert [%{id: ^tool_call_id}] = metadata.calls
    end
  end

  describe "subscribers" do
    test "a subscriber from before the start receives each event once", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = Pea.Session.new_id()

      assert :ok = Pea.subscribe(session)
      assert :ok = Pea.subscribe(session)
      ^session = start_session(server, session_id: session, subscribe: false)

      :ok = Pea.send(session, "hi")

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      refute_received {:pea_session, ^session, {:turn_end, _reason}}
    end

    test "every subscriber receives the events", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server, subscribe: false)
      test = self()

      other =
        spawn_link(fn ->
          :ok = Pea.subscribe(session)
          send(test, :subscribed)

          receive do
            {:pea_session, ^session, {:turn_end, reason}} -> send(test, {:other, reason})
          end
        end)

      assert_receive :subscribed
      monitor = Process.monitor(other)
      :ok = Pea.subscribe(session)
      :ok = Pea.send(session, "hi")

      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:other, :stop}, @turn
      assert_receive {:DOWN, ^monitor, :process, ^other, :normal}, @turn
    end

    test "an unsubscribed process receives nothing", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server, subscribe: false)

      :ok = Pea.subscribe(session)
      assert :ok = Pea.unsubscribe(session)
      assert :ok = Pea.unsubscribe(session)
      :ok = Pea.send(session, "hi")

      refute_receive {:pea_session, ^session, _event}, 500
    end

    test "a subscription outlives a server restart", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, subscribe: false, supervised: true)
      pid = Pea.whereis(session)
      :ok = Pea.subscribe(session)

      kill_session(pid)
      assert await_restart(session, pid)

      :ok = Pea.send(session, "after the crash")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "start_session/1 subscribes the caller, unless told not to", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      subscribed = start_session(server)
      unsubscribed = start_session(server, subscribe: false)

      :ok = Pea.send(subscribed, "hi")
      :ok = Pea.send(unsubscribed, "hi")

      assert_receive {:pea_session, ^subscribed, {:turn_end, :stop}}, @turn
      refute_receive {:pea_session, ^unsubscribed, _event}, 500
    end

    test "a failed start_session/1 takes back only the subscription it added", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      model = %{@model | opts: [base_url: server.base_url]}
      running = start_session(server, subscribe: false)
      subscribed = start_session(server)

      assert {:error, {:already_started, _pid}} =
               Pea.start_session(session_id: running, model: model)

      assert {:error, {:already_started, _pid}} =
               Pea.start_session(session_id: subscribed, model: model)

      refute Subscribers.subscribed?(running)
      assert Subscribers.subscribed?(subscribed)
    end
  end

  describe "stray messages" do
    test "a stray :DOWN does not disturb the session", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      # The shape a retired request or task leaves behind, delivered by hand because
      # the session monitors nothing that this test can kill. A whole turn afterwards
      # is what says it was absorbed rather than fatal.
      send(pid, {:DOWN, make_ref(), :process, self(), :killed})

      :ok = Pea.send(session, "hi")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert {:idle, _data} = :sys.get_state(pid)
    end
  end

  describe "the session's lifetime" do
    test "is registered under its id, and only once", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      assert is_pid(Pea.whereis(session))

      assert {:error, {:already_started, pid}} =
               Pea.start_session(
                 session_id: session,
                 model: %{@model | opts: [base_url: server.base_url]}
               )

      assert pid == Pea.whereis(session)
    end

    test "stops on request", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)
      monitor = Process.monitor(pid)

      assert :ok = Pea.stop_session(session)

      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}

      # Nothing is asserted about the registry here on purpose: it drops a dead
      # session on its own monitor, which fires independently of this one, so the id
      # becomes free shortly after the exit rather than with it.
    end

    # The stop goes to the session supervisor, whichever supervisor holds it: a host that
    # runs a session in a tree of its own stops it with the same call, and its supervisor
    # sees a `:shutdown` from a `:transient` child, which is a child it forgets.
    test "stops a session another supervisor started", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = Pea.Session.new_id()
      model = %{@model | opts: [base_url: server.base_url]}
      opts = [session_id: session, model: model]

      {:ok, supervisor} =
        Supervisor.start_link([{SessionSupervisor, opts}], strategy: :one_for_one)

      pid = Pea.whereis(session)
      assert is_pid(pid)
      monitor = Process.monitor(pid)

      assert :ok = Pea.stop_session(session)

      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}

      assert [{SessionSupervisor, :undefined, :supervisor, _modules}] =
               Supervisor.which_children(supervisor)

      assert %{active: 0, supervisors: 1} = Supervisor.count_children(supervisor)

      Supervisor.stop(supervisor)
    end

    # Returns once every process of the session is down, so the registry is asked
    # nothing: it drops a dead process on its own monitor, a moment after the exit.
    test "a stop returns once the server, its supervisors and its tasks are down", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)
      pid = Pea.whereis(session)
      {:ok, _id, _actions} = BackgroundTasks.start(pid, BackgroundTasks.Echo, [], nil)

      processes =
        [
          pid,
          Registry.whereis({:session, session}),
          Registry.whereis({:background_tasks, session})
        ] ++
          Enum.map(Registry.tasks(session), fn {_id, task} -> task end)

      assert length(processes) == 4

      assert :ok = Pea.stop_session(session)

      refute Enum.any?(processes, &Process.alive?/1)
    end

    # The server is significant: one that stops on its own, without a crash, takes its
    # session supervisor and its tasks with it.
    test "a server that stops on its own takes its session down", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)
      pid = Pea.whereis(session)
      supervisor = Registry.whereis({:session, session})
      monitor = Process.monitor(supervisor)

      :ok = :gen_statem.stop(pid, :shutdown, :infinity)

      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :shutdown}, @turn
    end

    test "a crashed server comes back with a fresh task supervisor", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)
      pid = Pea.whereis(session)
      background_tasks_sup = Registry.whereis({:background_tasks, session})
      {:ok, _id, _actions} = BackgroundTasks.start(pid, BackgroundTasks.Echo, [], nil)

      kill_session(pid)
      restarted = await_restart(session, pid)

      fresh = Registry.whereis({:background_tasks, session})
      assert is_pid(fresh)
      assert fresh != background_tasks_sup
      assert Pea.tasks(restarted) == []
    end

    # Three restarts in five seconds is the supervisor default. The fourth crash stops
    # the session supervisor, and `Pea.Runtime.Sessions` does not restart it.
    test "a session that keeps crashing stops", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server)
      supervisor = Registry.whereis({:session, session})
      monitor = Process.monitor(supervisor)

      pid =
        Enum.reduce(1..3, Pea.whereis(session), fn _lap, pid ->
          kill_session(pid)
          await_restart(session, pid)
        end)

      kill_session(pid)

      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :shutdown}, @turn

      refute Enum.any?(
               DynamicSupervisor.which_children(Pea.Runtime.Sessions),
               &(elem(&1, 1) == supervisor)
             )
    end

    # "Any generation it is streaming": the request process ends on its monitor of the
    # session, so a stop mid-generation takes the request with it and nothing keeps
    # reading from the socket.
    test "a stop mid-generation ends the request" do
      {:ok, server} = LoopbackServer.start(script: stalling_script())
      session = start_session(server, @stalled)

      :ok = Pea.send(session, "count the lines in mix.exs")
      assert_receive {:pea_session, ^session, {:text_delta, _index, @partial}}, @turn
      assert {:streaming, %{stream: stream}} = :sys.get_state(Pea.whereis(session))
      monitor = Process.monitor(stream.pid)

      assert :ok = Pea.stop_session(session)

      assert_receive {:DOWN, ^monitor, :process, _request, _reason}, @turn
    end

    test "a session that is not running is not found" do
      assert Pea.whereis("no-such-session") == nil
      assert Pea.send("no-such-session", "hi") == {:error, :not_found}
      assert Pea.stop_session("no-such-session") == {:error, :not_found}
    end

    test "a pid that is not a running session is not found" do
      # A live process that is not a session.
      other = spawn(fn -> Process.sleep(:infinity) end)
      assert Pea.send(other, "hi") == {:error, :not_found}
      assert Pea.interrupt(other) == {:error, :not_found}
      assert Pea.stop_session(other) == {:error, :not_found}
      Process.exit(other, :kill)

      # A dead one.
      dead = spawn(fn -> :ok end)
      monitor = Process.monitor(dead)
      assert_receive {:DOWN, ^monitor, :process, ^dead, _}
      assert Pea.send(dead, "hi") == {:error, :not_found}
      assert Pea.interrupt(dead) == {:error, :not_found}
      assert Pea.stop_session(dead) == {:error, :not_found}
    end

    test "a host's child spec is a :transient supervisor" do
      assert %{restart: :transient, type: :supervisor} =
               SessionSupervisor.child_spec(session_id: "s1", storage: store())
    end

    test "a session with no store of its own restarts from the default store", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, supervised: true)
      pid = Pea.whereis(session)

      :ok = Pea.send(session, "before the crash")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, _before}, @turn

      kill_session(pid)

      assert restarted = await_restart(session, pid)
      refute restarted == pid

      :ok = Pea.send(session, "after the crash")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, after_crash}, @turn

      # The conversation the default store kept: the second request carries the turn
      # the killed process ran.
      roles = Enum.map(JSON.decode!(after_crash.body)["messages"], & &1["role"])

      assert roles == ["user", "assistant", "user"]
    end

    test "a session with a store comes back under its id, and continues", ctx do
      storage = store()
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage, supervised: true)
      pid = Pea.whereis(session)

      :ok = Pea.send(session, "before the crash")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, _before}, @turn

      kill_session(pid)

      # A different process, answering to the same name: the registry drops a dead
      # session on its own monitor and the test's supervisor starts a new one with the
      # options this one was started with.
      assert restarted = await_restart(session, pid)
      refute restarted == pid

      :ok = Pea.send(session, "after the crash")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, after_crash}, @turn

      # The whole point of the step: the second request carries the first turn, read off
      # the store by a process that was not there when it was written.
      assert JSON.decode!(after_crash.body)["messages"] == [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "before the crash"}]
               },
               %{"role" => "assistant", "content" => [%{"type" => "text", "text" => @haiku}]},
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "after the crash"}]
               }
             ]
    end

    test "refuses a model call's option at the top level, naming where it goes" do
      # `:max_tokens` is the one a caller reaching for a longer answer writes here:
      # ignored, the session would quietly answer with the default ceiling.
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} =
                 Pea.start_session(model: @model, max_tokens: 200)

        assert error.message =~ "[:max_tokens] are not a session's options"
        assert error.message =~ "go on the model"
      end)
    end

    test "refuses a retry option it does not know, naming it" do
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} =
                 Pea.start_session(model: @model, retry: [bogus: 1])

        assert error.message =~ ":bogus is not a retry option"
      end)
    end

    test "refuses :skills as an unknown option" do
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} = Pea.start_session(model: @model, skills: [])
        assert error.message =~ "[:skills] are not a session's options"
      end)
    end

    test "refuses a session with no model" do
      capture_log(fn ->
        assert {:error, %KeyError{key: :model}} = Pea.start_session(system: "hi")
      end)
    end

    test "refuses a declaration where a tool module belongs" do
      # The mistake worth naming: `:tools` took declarations before the session could
      # run them, and this is what the old spelling looks like now. Failing here says
      # so; failing where it would otherwise fail is a bad remote call inside a task,
      # one turn later.
      declaration = ToolDecl.new("read", "Read a file", %{"type" => "object"})

      # capture_log/1 only to keep the crash reports out of the suite's output: the
      # session raises in `init/1`, which is where the refusal has to happen.
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} = Pea.start_session(tools: [declaration])
        assert error.message =~ "tools are modules or {module, options} pairs"
      end)
    end

    test "refuses a malformed configured tool" do
      # The pair is the second accepted shape, so it has second-shape mistakes of its
      # own: options that are not a keyword list, a one-element tuple that looks like the
      # start of one, and a declaration where the module goes. Each is refused by name
      # rather than reaching a tool run with a context built from nonsense.
      declaration = ToolDecl.new("read", "Read a file", %{"type" => "object"})

      malformed = [
        {Tools.Echo, "not a keyword list"},
        {Tools.Echo},
        {declaration, []}
      ]

      capture_log(fn ->
        for tool <- malformed do
          assert {:error, %ArgumentError{} = error} = Pea.start_session(tools: [tool])
          assert error.message =~ "tools are modules or {module, options} pairs"
        end
      end)
    end

    test "refuses two tools claiming one name" do
      # Last-wins would leave one of the two unreachable while the model was told about
      # a tool of that name — and a name is the whole of the model's vocabulary for a
      # tool, so there is no way for the session to ask which one was meant.
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} =
                 Pea.start_session(tools: [Tools.Echo, Tools.EchoTwice])

        assert error.message =~ ~s(cannot claim one name)
        assert error.message =~ ~s("echo" by [Pea.Test.Tools.Echo, Pea.Test.Tools.EchoTwice])

        # The options do not make them different tools, and neither does the order.
        assert {:error, %ArgumentError{}} =
                 Pea.start_session(tools: [{Tools.EchoTwice, a: 1}, Tools.Echo])
      end)
    end

    test "refuses a codemode tool list that cannot be built" do
      capture_log(fn ->
        assert {:error, %ArgumentError{} = error} =
                 Pea.start_session(model: @model, tools: [{Tools.Echo, codemode: :on}])

        assert error.message == "echo has codemode: :on, and there is no :codemode option"
      end)
    end

    test "refuses a tool whose input schema cannot be built" do
      capture_log(fn ->
        assert {:error, %JSV.BuildError{} = error} =
                 Pea.start_session(tools: [Tools.Echo, Tools.BadSchema])

        assert error.reason == {:invalid_type, "whole"}
      end)
    end

    test "refuses a tool whose output schema cannot be built" do
      capture_log(fn ->
        assert {:error, %JSV.BuildError{} = error} =
                 Pea.start_session(tools: [Tools.Echo, Tools.BadOutputSchema])

        assert error.reason == {:invalid_type, "whole"}
      end)
    end
  end

  describe "status" do
    test "is :idle from the start, by id or by pid", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)

      assert Pea.status(session) == :idle
      assert Pea.status(Pea.whereis(session)) == :idle
    end

    test "is nil for an id nothing runs under, and for a pid that is not a session" do
      assert Pea.status("nobody-home") == nil
      assert Pea.status(self()) == nil
    end

    test "follows the server through a turn" do
      {:ok, server} = LoopbackServer.start(script: stalling_script())
      session = start_session(server, @stalled)

      :ok = Pea.send(session, "count the lines in mix.exs")
      assert_receive {:pea_session, ^session, {:text_delta, _index, @partial}}, @turn
      assert Pea.status(session) == :streaming

      assert :ok = Pea.interrupt(session)
      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn
      assert await_status(session, :idle) == :idle
    end

    test "sees a tool batch running", %{body: body} do
      session = weather_session(body, weather: [reporter: self()])

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, tool_call_id, tool}, @turn
      assert Pea.status(session) == :executing_tools

      send(tool, {:tool_go, tool_call_id})
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert await_status(session, :idle) == :idle
    end

    # The reason it is a registry read and not a call: a server that is not serving
    # its mailbox still answers. Suspended stands in for busy inside a callback.
    test "answers while the server is not serving messages", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      :ok = :sys.suspend(pid)

      try do
        assert Pea.status(session) == :idle
      after
        :ok = :sys.resume(pid)
      end
    end

    # `turn_end` is sent from inside the callback whose return lands the transition,
    # and the registry is written as it lands, so the event can arrive first. The
    # doc on `Pea.status/1` says so. A system call is served after the return, so
    # one `:sys.get_state/1` is the barrier.
    defp await_status(session, expected) do
      _synced = :sys.get_state(Pea.whereis(session))
      status = Pea.status(session)
      if status == expected, do: status, else: flunk("status was #{inspect(status)}")
    end

    test "is nil once a stopped session leaves the registry", %{body: body} do
      {:ok, server} = LoopbackServer.start(body: body)
      session = start_session(server)
      pid = Pea.whereis(session)

      assert :ok = Pea.stop_session(session)
      await_free(session, pid)

      assert Pea.status(session) == nil
    end
  end

  describe "a session with a store" do
    test "appends every entry as it is produced", ctx do
      storage = store()
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage)

      :ok = Pea.send(session, "hi")

      # Read as each announcement arrives rather than once the turn is over, because
      # a session that appended everything at the halt would pass the second read and
      # fail this one. What it cannot check is the order *within* a step — that the
      # write goes before the broadcast, so a subscriber told the log grew never reads
      # ahead of the store — since looking afterwards cannot tell "written first" from
      # "written before I looked".
      assert_receive {:pea_session, ^session, {:entries, [%Entry.UserMessage{} = user]}}, @turn
      assert {:ok, stored} = Storage.read_session(storage, session)
      assert user in stored

      assert_receive {:pea_session, ^session, {:entries, [%Entry.AssistantMessage{} = said]}},
                     @turn

      # In order, which is the shape the next session to hold this id reads it in.
      assert {:ok, stored} = Storage.read_session(storage, session)
      assert Log.order(stored) == {:ok, [user, said]}
    end

    test "continues a log left by a session that is no longer running", ctx do
      storage = store()
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage)
      pid = Pea.whereis(session)

      :ok = Pea.send(session, "first")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, _first}, @turn

      # Stopped on purpose, and so not restarted: that is the whole of `:transient`,
      # and it is what makes the start below a cold one.
      assert :ok = Pea.stop_session(session)
      assert await_free(session, pid) == nil

      # The same id and the same store, in a process that shares nothing with the first:
      # what a host does when somebody opens a conversation again, passing the id.
      assert ^session = start_session(server, storage: storage, session_id: session)

      :ok = Pea.send(session, "second")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert_receive {:loopback_request, second}, @turn

      assert JSON.decode!(second.body)["messages"] == [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "first"}]},
               %{"role" => "assistant", "content" => [%{"type" => "text", "text" => @haiku}]},
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "second"}]}
             ]
    end

    test "answers a message the log says nobody answered", ctx do
      storage = store()
      session_id = Pea.Session.new_id()

      :ok =
        Storage.append(storage, [stored_entry(session_id, "e1")])

      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage, session_id: session_id)

      # No `Pea.send/2` anywhere: a user-message leaf is a turn that was interrupted, and
      # resuming it is a call with that message as the history.
      assert_receive {:loopback_request, request}, @turn

      assert JSON.decode!(request.body)["messages"] == [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "e1"}]}
             ]

      assert_receive {:pea_session, ^session, {:entries, [%Entry.AssistantMessage{}]}}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "resumes a failed generation without executing its tool calls", ctx do
      storage = store()
      session_id = Pea.Session.new_id()
      call_id = "failed-call"
      error = Error.new(:transport, message: "socket closed")
      call = Content.tool_call(call_id, "reporting", %{})
      failed = Message.assistant([call], stop_reason: :error, error: error)

      entries =
        with_seqs([
          stored_entry(session_id, "try the tool"),
          Entry.assistant_message(session_id: session_id, message: failed),
          Entry.error(session_id: session_id, error: error, phase: "call_model")
        ])

      :ok = seed(storage, entries)
      {:ok, server} = LoopbackServer.start(body: ctx.body)

      session =
        start_session(server,
          storage: storage,
          session_id: session_id,
          tools: [{Tools.Reporting, reporter: self()}]
        )

      assert_receive {:loopback_request, _request}, @turn
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      refute_received {:tool_started, ^call_id, _pid}
      refute_received {:tool_finished, ^call_id}
    end

    test "runs a tool call the session before it died in the middle of", ctx do
      session =
        weather_session(ctx.body,
          storage: store(),
          weather: [reporter: self()],
          supervised: true
        )

      pid = Pea.whereis(session)

      :ok = Pea.send(session, "What's the weather in Melbourne?")

      # Killed while the tool is inside `execute/2`, which is the log a crash leaves that
      # cannot be read as a finished turn: the call is recorded and nothing answers it.
      assert_receive {:tool_started, @tool_call_id, first}, @turn
      kill_session(pid)

      # The batch went down with the session, so the call never runs twice at once.
      refute Process.alive?(first)

      assert restarted = await_restart(session, pid)
      refute restarted == pid

      # So the restarted session runs it again, in a batch of its own, before it calls
      # the model: a `tool_use` block no result answers is a request no provider accepts.
      assert_receive {:tool_started, @tool_call_id, second}, @turn
      refute second == first
      send(second, {:tool_go, @tool_call_id})

      assert_receive {:pea_session, ^session, {:entries, [%Entry.ToolResult{} = result]}}, @turn
      assert result.tool_call_id == @tool_call_id
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn

      assert_receive {:loopback_request, _asked}, @turn
      assert_receive {:loopback_request, answered}, @turn
      answered = JSON.decode!(answered.body)

      # The turn finishes as though it had never been interrupted: the history the second
      # request carries is the one a session that stayed up would have sent.
      assert Enum.map(answered["messages"], & &1["role"]) == ["user", "assistant", "user"]
      assert [%{"type" => "tool_result"} = sent] = List.last(answered["messages"])["content"]
      assert sent["tool_use_id"] == @tool_call_id
      assert sent["content"] == [%{"type" => "text", "text" => "Melbourne: 14 degrees, raining"}]
    end

    test "reads an interrupted turn back as one that is owed nothing", ctx do
      storage = store()

      {:ok, server} =
        LoopbackServer.start(scripts: [asks_for_weather(), LoopbackServer.sse(ctx.body)])

      session =
        start_session(server,
          tools: [{Tools.Weather, reporter: self()}],
          storage: storage
        )

      pid = Pea.whereis(session)

      :ok = Pea.send(session, "What's the weather in Melbourne?")
      assert_receive {:tool_started, @tool_call_id, _tool}, @turn
      assert_receive {:loopback_request, _asked}, @turn

      :ok = Pea.interrupt(session)

      assert_receive {:pea_session, ^session,
                      {:entries, [%Entry.ToolResult{}, %Entry.Interruption{} = marker]}},
                     @turn

      assert_receive {:pea_session, ^session, {:turn_end, :aborted}}, @turn

      assert :ok = Pea.stop_session(session)
      assert await_free(session, pid) == nil

      # What the store holds, in order: a call that was cancelled rather than one
      # nothing answered, and the marker after it.
      assert {:ok, entries} = Storage.read_session(storage, session)
      assert {:ok, stored} = Log.order(entries)
      assert List.last(stored) == marker

      assert Enum.map(stored, & &1.type) ==
               [:user_message, :assistant_message, :tool_result, :interruption]

      assert ^session = start_session(server, storage: storage, session_id: session)

      # So the new process neither calls the model nor runs the tool again: a restart does
      # not restart the work the user said to stop. This is the one thing the marker being
      # an entry rather than a note on the next message buys the resume.
      #
      # The state is the whole proof, and asserting it first is what makes the two
      # refutations free rather than 200ms each. `init/1` returns the `:resume` as an
      # internal event, and `:gen_statem` runs those ahead of every message — including
      # this `:sys.get_state/1` — so a resume that had asked for anything would have left
      # this session in `:streaming` or `:executing_tools` by the time it answered.
      assert {:idle, _data} = :sys.get_state(Pea.whereis(session))
      refute_received {:loopback_request, _resumed}
      refute_received {:tool_started, @tool_call_id, _again}

      # And the log it read back is sendable, which is the round trip through the codec:
      # the second script answers, so the request was not refused.
      :ok = Pea.send(session, "never mind, write a haiku")
      assert_receive {:pea_session, ^session, {:turn_end, :stop}}, @turn
    end

    test "stops rather than starting empty when its store cannot be read" do
      # An empty log and a log nobody could read are answers to different questions, and
      # a session that started fresh on this would answer the next message as a stranger.
      capture_log(fn ->
        assert {:error, {:shutdown, {:storage_unreadable, {:storage_failure, :refused}}}} =
                 Pea.start_session(storage: {Refusing, :read})
      end)
    end

    test "stops when the stored log has a gap" do
      storage = store()
      session_id = Pea.Session.new_id()

      :ok = Storage.append(storage, [stored_entry(session_id, "e2", 1)])

      capture_log(fn ->
        assert {:error, {:shutdown, {:storage_unreadable, {:gap, 0}}}} =
                 Pea.start_session(storage: storage, session_id: session_id)
      end)
    end

    test "appends every entry in order, ending on the newest", ctx do
      storage = store()
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: storage)

      :ok = Pea.send(session, "hi")
      events = drain(session)

      appended = for {:entries, entries} <- events, do: entries
      assert length(appended) >= 2

      # Every appended entry is in the log, in order, and nothing else is.
      assert {:ok, entries} = Storage.read_session(storage, session)
      assert {:ok, ordered} = Log.order(entries)

      assert ordered == List.flatten(appended)
    end

    test "crashes rather than carrying on when its store refuses a write", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: {Refusing, :append})
      pid = Pea.whereis(session)
      monitor = Process.monitor(pid)

      capture_log(fn ->
        :ok = Pea.send(session, "hi")

        # No error entry, because writing one is what just failed — and no model call
        # either: the entry is written before the request it belongs to goes out, so a
        # session that cannot record the message never asks about it.
        assert_receive {:DOWN, ^monitor, :process, ^pid, {%RuntimeError{} = error, _stack}},
                       @turn

        assert error.message =~ "its log is now behind what it has done"
        refute_received {:loopback_request, _request}
      end)
    end

    test "stops when another writer has taken the seq it writes", ctx do
      {:ok, server} = LoopbackServer.start(body: ctx.body)
      session = start_session(server, storage: {Refusing, :taken})
      pid = Pea.whereis(session)
      monitor = Process.monitor(pid)

      capture_log(fn ->
        :ok = Pea.send(session, "hi")

        assert_receive {:DOWN, ^monitor, :process, ^pid,
                        {:shutdown, {:seq_taken, {^session, 0}}}},
                       @turn

        refute_received {:loopback_request, _request}
      end)
    end
  end
end
