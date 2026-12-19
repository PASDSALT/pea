defmodule Pea.Tool.RunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Pea.Content
  alias Pea.Message
  alias Pea.Test.Env, as: TestEnv
  alias Pea.Test.Tools
  alias Pea.Tool.Context
  alias Pea.Tool.Runner

  doctest Pea.Tool.Runner

  @tools [
    Tools.Echo,
    Tools.Failing,
    Tools.Crashing,
    Tools.Unrenderable,
    Tools.Leaving,
    Tools.Reporting,
    Tools.ReportingSequential,
    Tools.Trapping,
    Tools.Large
  ]

  # Every wait for a tool's own report. A deadline, not a delay: a green run never
  # spends it. The 100 ms default is one a loaded suite misses, and the tools these
  # tests wait on report before they do anything else.
  @report 2_000

  setup do
    {:ok, context: Context.new(root: "/app", session_id: "s1", opts: [reporter: self()])}
  end

  defp call(id, name, arguments \\ %{}), do: Content.tool_call(id, name, arguments)

  defp waiting(id, name \\ "reporting"), do: call(id, name, %{"wait" => true})

  defp run(calls, context, opts \\ []) do
    Runner.run(calls, context, Keyword.put_new(opts, :tools, @tools))
  end

  describe "run/3" do
    test "answers every call, in the order the calls arrived", %{context: context} do
      calls = [
        call("c1", "echo", %{"text" => "first"}),
        call("c2", "echo", %{"text" => "second"}),
        call("c3", "echo", %{"text" => "third"})
      ]

      results = run(calls, context)

      assert Enum.map(results, & &1.tool_call_id) == ["c1", "c2", "c3"]
      assert Enum.map(results, &Message.text/1) == ["first", "second", "third"]
      assert Enum.map(results, & &1.tool_name) == ["echo", "echo", "echo"]
    end

    # Position is not the same claim as the one above: these two finish in a known,
    # reversed order, so a runner that returned results as they arrived would pass
    # that test and fail this one.
    test "a slow call keeps its position", %{context: context} do
      task = Task.async(fn -> run([waiting("slow"), call("fast", "reporting")], context) end)

      assert_receive {:tool_started, "slow", slow}, @report
      assert_receive {:tool_finished, "fast"}, @report
      send(slow, {:tool_go, "slow"})

      assert Enum.map(Task.await(task), & &1.tool_call_id) == ["slow", "fast"]
    end

    test "each call runs under its own tool_call_id", %{context: context} do
      results = run([call("c1", "reporting"), call("c2", "reporting")], context)

      # From inside execute/2, not from the result: run/3 stamps the id on the result
      # from the call either way, so only the tool can say which id it was handed.
      assert_received {:tool_started, "c1", _c1}
      assert_received {:tool_started, "c2", _c2}

      assert Enum.map(results, &Message.text/1) == [
               "reporting ran for c1",
               "reporting ran for c2"
             ]
    end

    test "a context carrying a tool_call_id has it replaced per call", %{context: context} do
      results = run([call("c1", "echo", %{"text" => "hi"})], %{context | tool_call_id: "stale"})

      assert Enum.map(results, & &1.tool_call_id) == ["c1"]
    end

    test "nothing to run needs no tools and spawns nothing", %{context: context} do
      assert Runner.run([], context) == []
    end

    test "a tool's own failure is its own rendering, not the runner's", %{context: context} do
      [result] = run([call("c1", "failing")], context)

      assert result.error?
      assert Message.text(result) == "failing failed: nothing to be done"
    end
  end

  describe "a parallel batch" do
    # The only deterministic evidence of concurrency: both tools are inside execute/2
    # at the same moment, because neither can finish until this test says so. A
    # sequential runner cannot reach the second assertion at all, rather than failing
    # on a timing margin.
    test "runs two calls at the same time", %{context: context} do
      task = Task.async(fn -> run([waiting("c1"), waiting("c2")], context) end)

      assert_receive {:tool_started, "c1", c1}, @report
      assert_receive {:tool_started, "c2", c2}, @report
      refute_received {:tool_finished, _id}

      send(c1, {:tool_go, "c1"})
      send(c2, {:tool_go, "c2"})

      assert length(Task.await(task)) == 2
    end

    # The mutation of the test above: with the ceiling at one, the second call cannot
    # start until the first has finished. Both tests use the same fixture, so this is
    # what shows the concurrency above came from the runner and not from the tool.
    test "honours an explicit max_concurrency", %{context: context} do
      task =
        Task.async(fn -> run([waiting("c1"), waiting("c2")], context, max_concurrency: 1) end)

      assert_receive {:tool_started, "c1", c1}, @report
      refute_receive {:tool_started, "c2", _pid}, 50

      send(c1, {:tool_go, "c1"})

      assert_receive {:tool_started, "c2", c2}, @report
      send(c2, {:tool_go, "c2"})
      assert length(Task.await(task)) == 2
    end
  end

  describe "one sequential tool makes the batch sequential" do
    test "the parallel calls beside it run one at a time", %{context: context} do
      calls = [waiting("c1"), waiting("c2", "reporting_sequential"), waiting("c3")]

      task = Task.async(fn -> run(calls, context) end)

      # Every call has to be released before the next one can start, so at no point
      # were two tools inside execute/2 — which is what "one at a time" means, and
      # which the results themselves cannot show. Tools that returned immediately
      # would report in this order most of the time on a parallel runner too, and pass
      # while proving nothing.
      for id <- ["c1", "c2", "c3"] do
        assert_receive {:tool_started, ^id, pid}, @report
        # With a wait rather than `refute_received`: a parallel runner spawns the other
        # tasks a moment after this one, so an immediate check passes on a batch that
        # was about to run all three at once.
        refute_receive {:tool_started, _other_id, _other_pid}, 50

        send(pid, {:tool_go, id})
        assert_receive {:tool_finished, ^id}, @report
      end

      assert Enum.map(Task.await(task), & &1.tool_call_id) == ["c1", "c2", "c3"]
    end

    test "an explicit max_concurrency cannot lower the floor", %{context: context} do
      calls = [waiting("c1"), call("c2", "reporting_sequential")]

      task = Task.async(fn -> run(calls, context, max_concurrency: 8) end)

      assert_receive {:tool_started, "c1", c1}, @report
      refute_receive {:tool_started, "c2", _pid}, 50

      send(c1, {:tool_go, "c1"})

      assert_receive {:tool_started, "c2", _c2}, @report
      assert length(Task.await(task)) == 2
    end

    # A configured tool reaches `sequential?/1` as a pair, so the mode is read through
    # `Pea.Tool.module/1` — a tool whose options were set is still sequential.
    test "a configured sequential tool makes it sequential too", %{context: context} do
      calls = [waiting("c1"), call("c2", "reporting_sequential")]
      tools = [Tools.Reporting, {Tools.ReportingSequential, reporter: self()}]

      task = Task.async(fn -> run(calls, context, tools: tools, max_concurrency: 8) end)

      assert_receive {:tool_started, "c1", c1}, @report
      refute_receive {:tool_started, "c2", _pid}, 50

      send(c1, {:tool_go, "c1"})

      assert_receive {:tool_started, "c2", _c2}, @report
      assert length(Task.await(task)) == 2
    end

    test "a name no tool answers to does not make it sequential", %{context: context} do
      calls = [waiting("c1"), call("c2", "list_files"), waiting("c3")]

      task = Task.async(fn -> run(calls, context, max_concurrency: 4) end)

      assert_receive {:tool_started, "c1", c1}, @report
      assert_receive {:tool_started, "c3", c3}, @report

      send(c1, {:tool_go, "c1"})
      send(c3, {:tool_go, "c3"})

      assert Enum.map(Task.await(task), & &1.tool_call_id) == ["c1", "c2", "c3"]
    end
  end

  describe "a call that fails without the tool saying so" do
    test "a crashing tool becomes an error result naming the tool", %{context: context} do
      calls = [call("c1", "crashing"), call("c2", "echo", %{"text" => "ok"})]

      # with_log/1 only to keep the crash report out of the suite's output. The report
      # itself is wanted: it is where the stacktrace this result drops lives.
      {[crashed, echoed], log} = with_log(fn -> run(calls, context) end)

      assert log =~ "tool blew up"

      assert crashed.error?
      assert crashed.tool_call_id == "c1"
      assert crashed.tool_name == "crashing"

      # Equality rather than `=~`, which is also what says a stacktrace is not what the
      # model reads: no `tool.ex` frame and no `Pea.Tool.run` can survive it.
      assert Message.text(crashed) == "crashing crashed: RuntimeError: tool blew up"

      # The point of isolating it: the batch is still answerable in full, so the turn
      # fails for the tool's reason rather than for a missing result.
      refute echoed.error?
      assert Message.text(echoed) == "ok"
    end

    test "a tool that exits rather than raising is described too", %{context: context} do
      {[result], _log} = with_log(fn -> run([call("c1", "leaving")], context) end)

      assert result.error?
      assert Message.text(result) == "leaving crashed: :no_thanks"
    end

    test "a tool that throws is described without the catch wrapper's stacktrace",
         %{context: context} do
      calls = [call("c1", "leaving", %{"how" => "throw"})]

      {[result], _log} = with_log(fn -> run(calls, context) end)

      assert result.error?
      assert Message.text(result) == "leaving crashed: {:nocatch, :nowhere_to_go}"
    end

    test "content a tool result cannot carry fails the same way", %{context: context} do
      {[result], log} = with_log(fn -> run([call("c1", "unrenderable")], context) end)

      assert log =~ "ArgumentError"
      assert result.error?
      assert Message.text(result) =~ "unrenderable crashed: ArgumentError:"
      assert Message.text(result) =~ "neither {:ok, content} nor {:error, content}"
    end

    test "a call that outlives the timeout becomes an error result", %{context: context} do
      calls = [waiting("c1"), call("c2", "echo", %{"text" => "ok"})]

      [timed_out, echoed] = run(calls, context, timeout: 50)

      assert timed_out.error?
      assert timed_out.tool_call_id == "c1"
      assert timed_out.tool_name == "reporting"
      assert Message.text(timed_out) == "reporting: killed after 50ms without returning a result"

      refute echoed.error?
    end

    test "the timeout kills the tool rather than only stopping the wait", %{context: context} do
      run([waiting("c1")], context, timeout: 50)

      # It reported starting and was killed inside `receive`, so it never reached the
      # line after. A runner that stopped waiting without killing would leave the tool
      # sitting there holding whatever it holds.
      assert_received {:tool_started, "c1", _pid}
      refute_receive {:tool_finished, "c1"}, 50
    end

    test "each call carries the timeout as its deadline", %{context: context} do
      [result] = run([call("c1", "deadline")], context, tools: [Tools.Deadline], timeout: 5_000)

      left = String.to_integer(Message.text(result))
      assert left in 4_000..5_000
    end

    # The deadline is what lets a tool that cleans up after itself stop first. Bash
    # killed by the runner would answer with the runner's text, not its own.
    @tag :tmp_dir
    test "a bash command outliving the timeout is killed by bash", %{tmp_dir: tmp_dir} do
      context = Context.new(root: tmp_dir, session_id: "s1")
      calls = [call("c1", "bash", %{"command" => "sleep 10"})]

      [result] = run(calls, context, tools: [Pea.Tool.Bash], timeout: 3_000)

      assert result.error?
      assert Message.text(result) =~ "bash: killed after"
      assert Message.text(result) =~ "along with anything it started"
    end

    test "a name no tool answers to is an error result, not a raise", %{context: context} do
      [result] = run([call("c1", "list_files", %{"path" => "."})], context)

      assert result.error?
      assert result.tool_call_id == "c1"
      assert result.tool_name == "list_files"

      # The whole text, so it is also the assertion that the names the batch *does*
      # have are not listed back to the model: `echo` cannot appear beside this.
      assert Message.text(result) == "no such tool: list_files"
    end
  end

  describe "the batch's own supervisor" do
    # What `Pea.interrupt/1` rests on: killing the process waiting on a batch has to
    # take the calls with it, or an abandoned turn leaves a `bash` running with nobody
    # to read its output. An app-wide supervisor would leave the tool below alive.
    test "the caller's death takes a call still running with it", %{context: context} do
      # Both signals, because a session interrupting a batch sends `:shutdown` and a
      # session that is itself killed sends `:kill`. The log capture is for the second:
      # a supervisor whose parent was killed reports its own death.
      capture_log(fn ->
        for reason <- [:shutdown, :kill] do
          caller = spawn(fn -> run([waiting("c1")], context) end)

          assert_receive {:tool_started, "c1", tool}, @report
          ref = Process.monitor(tool)

          Process.exit(caller, reason)

          assert_receive {:DOWN, ^ref, :process, ^tool, _died}, @report
          refute_received {:tool_finished, "c1"}
        end
      end)
    end

    # The signal is *trappable*, which is what `Pea.Tool.Bash` needs it to be: a tool
    # given no chance to run its own cleanup leaves an orphaned process group behind, so
    # a shutdown has to arrive as a message rather than as a kill.
    test "a shutdown reaches a tool that traps exits", %{context: context} do
      caller = spawn(fn -> run([waiting("c1", "trapping")], context) end)

      assert_receive {:tool_started, "c1", tool}, @report
      ref = Process.monitor(tool)

      Process.exit(caller, :shutdown)

      assert_receive {:tool_shutdown, "c1", :shutdown}, @report
      assert_receive {:DOWN, ^ref, :process, ^tool, :shutdown}, @report
      refute_received {:tool_finished, "c1"}
    end

    # A supervisor per batch is a supervisor per turn, so one left behind is a leak a
    # long-running session would accumulate. Asserted through the caller's links, since
    # that is the only place the batch's supervisor is named.
    test "a batch that finished leaves nothing linked to its caller", %{context: context} do
      parent = self()

      spawn_link(fn ->
        run([call("c1", "echo", %{"text" => "hi"})], context)

        send(parent, Process.info(self(), :links))
      end)

      assert_receive {:links, links}, @report
      assert links == [parent]
    end
  end

  describe ":tools" do
    # No set to fall back to, now that there is no table of the tools this build ships:
    # a batch answers the calls its caller gave it tools for and nothing else.
    test "is required", %{context: context} do
      assert_raise KeyError, fn ->
        Runner.run([call("c1", "echo", %{"text" => "hi"})], context)
      end
    end

    test "the tools given are the whole set", %{context: context} do
      calls = [call("c1", "echo", %{"text" => "hi"}), call("c2", "read", %{"path" => "x"})]

      [echoed, read] = run(calls, context, tools: [Tools.Echo])

      assert Message.text(echoed) == "hi"
      assert Message.text(read) == "no such tool: read"
    end

    # The whole point of a tool carrying its own options, and the thing one list for the
    # whole batch could not express: `Pea.Tool.Read` and `Pea.Tool.Edit` both cap bytes
    # under `:max_bytes`, and in one session each needs its own number.
    test "two tools in one batch each read their own value for one key", %{context: context} do
      calls = [call("c1", "configured"), call("c2", "configured_peer")]
      tools = [{Tools.Configured, limit: 10}, {Tools.ConfiguredPeer, limit: 99}]

      assert Enum.map(run(calls, context, tools: tools), &Message.text/1) ==
               ["limit: 10", "limit: 99"]
    end

    # The merge, in both directions. A batch-wide `opts` is a direct caller's, so it
    # reaches a bare tool rather than being discarded; a tool's own option wins over it,
    # so configuring one tool does not depend on what the batch was given.
    test "a tool's own option beats the context's, and a bare tool keeps the context's" do
      context = Context.new(root: "/app", opts: [limit: "from the batch"])
      calls = [call("c1", "configured"), call("c2", "configured_peer")]
      tools = [Tools.Configured, {Tools.ConfiguredPeer, limit: "its own"}]

      assert Enum.map(run(calls, context, tools: tools), &Message.text/1) ==
               ["limit: from the batch", "limit: its own"]
    end
  end

  describe ":max_result_bytes" do
    defp large(text, times, extra \\ %{}) do
      call("c1", "large", Map.merge(%{"text" => text, "times" => times}, extra))
    end

    @tag :tmp_dir
    test "a result over the cap keeps its head and tail and spills the whole",
         %{context: context, tmp_dir: tmp_dir} do
      whole = String.duplicate("a", 500_000) <> String.duplicate("z", 500_000)

      [result] =
        run([call("c1", "echo", %{"text" => whole})], context,
          max_result_bytes: 1_000,
          output_dir: tmp_dir
        )

      path = Path.join(tmp_dir, "echo-result-s1-c1.log")
      text = Message.text(result)

      assert text ==
               String.duplicate("a", 500) <>
                 "\n... 999000 of 1000000 bytes were cut from the middle ...\n" <>
                 "... the whole of the result is in #{path} ...\n" <>
                 String.duplicate("z", 500)

      assert File.read!(path) == whole
    end

    @tag :tmp_dir
    test "the whole result is written in the context's env", %{tmp_dir: tmp_dir} do
      env = TestEnv.new(tmp_dir, test: self())
      context = Context.new(root: tmp_dir, session_id: "s1", env: env)

      [result] = run([large("a", 1_000)], context, max_result_bytes: 100, output_dir: "spill")

      path = Path.join(tmp_dir, "spill/large-result-s1-c1.log")
      assert_received {:env_write, ^path}
      assert Message.text(result) =~ "the whole of the result is in spill/large-result-s1-c1.log"
      assert File.read!(path) == String.duplicate("a", 1_000)
    end

    test "a result at the cap is untouched", %{context: context} do
      [result] = run([large("a", 1_000)], context, max_result_bytes: 1_000)

      assert Message.text(result) == String.duplicate("a", 1_000)
    end

    # Two-byte characters and a cap of 1002 put both cuts one byte inside a character.
    @tag :tmp_dir
    test "multi-byte text is cut between characters", %{context: context, tmp_dir: tmp_dir} do
      [result] = run([large("é", 10_000)], context, max_result_bytes: 1_002, output_dir: tmp_dir)

      [head, rest] = String.split(Message.text(result), "\n... ", parts: 2)
      tail = rest |> String.split(" ...\n") |> List.last()

      assert head == String.duplicate("é", 250)
      assert tail == String.duplicate("é", 250)
    end

    @tag :tmp_dir
    test "an error result is capped too", %{context: context, tmp_dir: tmp_dir} do
      [result] =
        run([large("a", 10_000, %{"error" => true})], context,
          max_result_bytes: 100,
          output_dir: tmp_dir
        )

      assert result.error?
      assert Message.text(result) =~ "9900 of 10000 bytes were cut from the middle"
    end

    @tag :tmp_dir
    test "text blocks are measured together and images keep their places",
         %{context: context, tmp_dir: tmp_dir} do
      [result] =
        run([large("a", 99, %{"image" => true})], context,
          max_result_bytes: 99,
          output_dir: tmp_dir
        )

      assert [%Content.Image{}, %Content.Text{text: text}, %Content.Image{}] = result.content
      assert text =~ "1 of 100 bytes were cut from the middle"
      assert String.ends_with?(text, "a!")

      assert File.read!(Path.join(tmp_dir, "large-result-s1-c1.log")) ==
               String.duplicate("a", 99) <> "!"
    end

    @tag :tmp_dir
    test "a failed write is in the note", %{context: context, tmp_dir: tmp_dir} do
      blocked = Path.join(tmp_dir, "file")
      File.write!(blocked, "")

      [result] = run([large("a", 1_000)], context, max_result_bytes: 100, output_dir: blocked)

      assert Message.text(result) =~
               "the whole of the result could not be written to #{blocked}/large-result-s1-c1.log"
    end

    @tag :tmp_dir
    test "read and bash at their own caps stay under the default", %{tmp_dir: tmp_dir} do
      context = Context.new(root: tmp_dir, session_id: "s1", opts: [output_dir: tmp_dir])
      File.write!(Path.join(tmp_dir, "big.txt"), String.duplicate("é", 1_000_000))

      calls = [
        call("c1", "read", %{"path" => "big.txt"}),
        call("c2", "bash", %{"command" => "yes é | head -c 2000000"})
      ]

      results = run(calls, context, tools: [Pea.Tool.Read, Pea.Tool.Bash], output_dir: tmp_dir)

      for result <- results do
        refute result.error?
        assert byte_size(Message.text(result)) > 60_000
        refute Message.text(result) =~ "cut from the middle"
      end

      refute File.exists?(Path.join(tmp_dir, "read-result-s1-c1.log"))
      refute File.exists?(Path.join(tmp_dir, "bash-result-s1-c2.log"))
    end
  end
end
