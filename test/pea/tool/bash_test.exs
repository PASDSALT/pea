defmodule Pea.Tool.BashTest do
  use ExUnit.Case, async: true

  import Pea.Test.Clock
  import Pea.Test.Files

  alias Pea.Message
  alias Pea.Test.Env, as: TestEnv
  alias Pea.Test.Sessions
  alias Pea.Tool
  alias Pea.Tool.Bash
  alias Pea.Tool.Context
  alias Pea.Tool.ManageTask

  doctest Pea.Tool.Bash

  describe "spec/1" do
    test "names itself and requires a command" do
      spec = Bash.spec([])

      assert spec.name == "bash"
      assert spec.input_schema["required"] == ["command"]
      assert spec.input_schema["properties"]["command"]["type"] == "string"
    end

    # The model is what knows whether it asked for `ls` or for a four-minute suite, so
    # the deadline is an argument — and the description says there is a ceiling, because
    # a model told of the limit does not ask for ten minutes.
    test "the deadline is the model's to set, and the ceiling is stated" do
      spec = Bash.spec([])
      timeout = spec.input_schema["properties"]["timeout_ms"]

      assert timeout["type"] == "integer"
      assert timeout["description"] =~ "120000"
      assert timeout["description"] =~ "clamped"
      assert spec.description =~ "background task"
      refute "timeout_ms" in spec.input_schema["required"]
    end

    test "spec/1 reports a configured :timeout default and ignores invalid ones" do
      spec = Bash.spec(timeout: 300_000)
      timeout = spec.input_schema["properties"]["timeout_ms"]

      assert timeout["description"] =~ "300000"
      refute timeout["description"] =~ "120000"

      assert Bash.spec(timeout: nil).input_schema["properties"]["timeout_ms"]["description"] =~
               "120000"
    end
  end

  describe "spec/1, the background argument" do
    test "is offered by default, and says what it is for" do
      background = Bash.spec([]).input_schema["properties"]["background"]

      assert background["type"] == "boolean"
      assert background["description"] =~ "manage_task"
      assert background["description"] =~ "notification"
      refute "background" in Bash.spec([]).input_schema["required"]
    end
  end

  describe "execute/2, in the background" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)
      {session, pid} = Sessions.idle_session(root: root)

      context =
        Context.new(root: root, session: pid, session_id: session, tool_call_id: "c1")

      {:ok, root: root, session: session, context: context}
    end

    test "starts a task and names it, its command, and its actions", ctx do
      assert {:ok, "Started background task " <> <<id::binary-size(6), rest::binary>>} =
               Bash.execute(%{"command" => "sleep 30", "background" => true}, ctx.context)

      assert rest == " (bash: sleep 30).\nActions: wait, stop, logs. Use manage_task."
      assert [%{id: ^id, kind: "bash", summary: "sleep 30"}] = Pea.tasks(ctx.session)
      assert {:ok, _summary} = Pea.task_action(ctx.session, id, "stop")
    end

    test "manage_task wait returns when a background bash task finishes", ctx do
      assert {:ok, "Started background task " <> <<id::binary-size(6), _rest::binary>>} =
               Bash.execute(
                 %{"command" => "sleep 0.2; echo done", "background" => true},
                 ctx.context
               )

      assert ManageTask.execute(
               %{"task" => id, "action" => "wait", "args" => %{"timeout_ms" => 5_000}},
               ctx.context
             ) == {:ok, "task finished (normal)"}

      assert_receive {:pea_session, _session,
                      {:entries, [%Pea.Session.Entry.Notification{source: "task:" <> ^id}]}},
                     2_000
    end

    test "a command that exits reaches the model as a notification", ctx do
      assert {:ok, "Started background task " <> <<id::binary-size(6), _rest::binary>>} =
               Bash.execute(%{"command" => "echo hi; exit 3", "background" => true}, ctx.context)

      assert_receive {:pea_session, _session, {:task_output, ^id, "hi\n"}}, 2_000

      assert_receive {:pea_session, _session,
                      {:entries, [%Pea.Session.Entry.Notification{} = entry]}},
                     2_000

      assert entry.source == "task:#{id}"

      assert entry.content == [
               Pea.Content.text("bash task exited with status 3: echo hi; exit 3"),
               Pea.Content.text("hi\n")
             ]
    end

    test "the tool's output options reach the task", ctx do
      context = %{ctx.context | opts: [max_output_bytes: 4, output_dir: ctx.root]}

      assert {:ok, _started} =
               Bash.execute(%{"command" => "seq 1 100", "background" => true}, context)

      assert_receive {:pea_session, _session,
                      {:entries, [%Pea.Session.Entry.Notification{} = entry]}},
                     2_000

      assert [_note, %Pea.Content.Text{text: text}] = entry.content
      assert shown(text) == "100\n"
      assert text =~ "showing the last 4 of 292 bytes"
      assert File.read!(spill_path(text)) == elem(System.cmd("seq", ["1", "100"]), 0)
      assert Path.dirname(spill_path(text)) == ctx.root
    end

    test "false runs the command in the foreground", ctx do
      assert Bash.execute(%{"command" => "echo hi", "background" => false}, ctx.context) ==
               {:ok, "hi\n"}
    end

    test "a value that is not a boolean is refused", ctx do
      result = Tool.run(Bash, %{"command" => "echo hi", "background" => "yes"}, ctx.context)

      assert result.error?

      assert Message.text(result) ==
               ~s(bash: invalid arguments:\n"background": value is not of type boolean)
    end

    test "outside a session it is refused", %{root: root} do
      context = Context.new(root: root, tool_call_id: "c1")

      assert Bash.execute(%{"command" => "sleep 30", "background" => true}, context) ==
               {:error,
                "bash: a background command needs a session to run under, and this call has none"}
    end

    # The task runs in the session's root, which is the one the check is made against.
    test "a session root that is not a directory is refused before anything is spawned" do
      {session, pid} = Sessions.idle_session(root: "/no/such/dir")

      context =
        Context.new(root: "/no/such/dir", session: pid, session_id: session, tool_call_id: "c1")

      assert Bash.execute(%{"command" => "sleep 30", "background" => true}, context) ==
               {:error, "bash: /no/such/dir is not a directory, so no command can be run there"}

      assert Pea.tasks(session) == []
    end
  end

  describe "execution_mode/0" do
    test "a command can do anything, so nothing runs beside it" do
      assert Bash.execution_mode() == :sequential
    end
  end

  describe "execute/2, the arguments" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a command that is not a non-empty string is refused", %{root: root} do
      for value <- [42, ["ls"], %{}] do
        assert refused(root, %{"command" => value}) ==
                 ~s(bash: invalid arguments:\n"command": value is not of type string)
      end

      assert refused(root, %{"command" => ""}) ==
               ~s(bash: invalid arguments:\n"command": value length must be at least 1 but is 0)

      for arguments <- [%{"command" => nil}, %{"cmd" => "ls"}] do
        assert refused(root, arguments) ==
                 "bash: invalid arguments:\nproperty 'command' is required"
      end
    end

    # A string of digits is the mistake a model actually makes, and it is refused rather
    # than parsed: told which shape was wanted, it sends that shape next time.
    test "a deadline that is not a positive integer is refused", %{root: root} do
      for value <- ["5000", 1.5, [300]] do
        assert refused(root, %{"command" => "ls", "timeout_ms" => value}) ==
                 ~s(bash: invalid arguments:\n"timeout_ms": value is not of type integer)
      end

      for value <- [0, -1] do
        assert refused(root, %{"command" => "ls", "timeout_ms" => value}) ==
                 ~s(bash: invalid arguments:\n"timeout_ms": value #{value} is lower than minimum 1)
      end
    end

    # A key present and null is the same request as a key left out — a model that sent
    # `"timeout_ms": null` asked for the default rather than for nothing.
    test "an explicit null deadline is the default", %{root: root} do
      assert run("echo hi", root, timeout_ms: nil) == {:ok, "hi\n"}
    end
  end

  describe "execute/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # A command that succeeded reads as its own output and nothing else — the model asked
    # for `echo`, and a prefix would only be in the way.
    test "output comes back unadorned with a zero status", %{root: root} do
      assert run("echo hello", root) == {:ok, "hello\n"}
    end

    # A command that printed nothing and a command whose output was lost look identical
    # as an empty string, and an empty tool result reads as a tool that did not work.
    test "a command with no output is still a success, and says so", %{root: root} do
      assert run("true", root) == {:ok, "bash: exit status 0, no output"}
    end

    # :stderr_to_stdout, which is what a terminal does: a compiler's warnings belong
    # beside the line of output they are about, and a model reading two separate
    # streams has to reconstruct the order itself.
    test "stderr arrives interleaved with stdout", %{root: root} do
      assert run("echo one; echo two >&2; echo three", root) == {:ok, "one\ntwo\nthree\n"}
    end

    test "the command runs in the session root", %{root: root} do
      write!(root, "here.txt", "found me\n")

      assert run("cat here.txt", root) == {:ok, "found me\n"}
    end

    test "a non-zero exit is an error leading with the status, then the output", %{root: root} do
      assert run("echo boom; exit 3", root) == {:error, "bash: exit status 3\nboom\n"}
    end

    test "a command spanning several lines is one script", %{root: root} do
      command = "x=1\nif [ \"$x\" = 1 ]; then\n  echo yes\nfi"

      assert run(command, root) == {:ok, "yes\n"}
    end

    # Why the /dev/null redirection shares the command's first line rather than taking
    # one of its own. Asserted against bare `bash -c` rather than against a literal,
    # because bash's numbering is bash's business — this version reports an error on
    # line 2 as "line 1" — and the only claim being made is that Pea does not move it.
    # Put the redirection on its own line and every number here shifts by one.
    test "bash's line numbers are the command's own", %{root: root} do
      command = "echo one\nsyntax ) error"

      assert {:error, "bash: exit status 2\n" <> output} = run(command, root)
      assert output =~ ~r{^one\n/tmp/pea/cmd-\S+\.sh: line 2: syntax error near unexpected token}
    end

    test "the command's text is in no shell's arguments, and the file goes", %{root: root} do
      marker = "pea-#{System.unique_integer([:positive])}-marker"

      assert {:ok, out} = run("ps -eo args | grep -c '#{marker}' || true", root)
      # Only grep's own arguments hold the marker.
      assert out == "1\n"
      assert Path.wildcard("/tmp/pea/cmd-*-#{marker}*") == []
    end

    # Measured before this tool was written: with stdin left as a pipe to the beam, a
    # bare `cat` waits for bytes nobody will ever send and burns the whole timeout.
    # The redirection turns that into the EOF a non-interactive command should see.
    test "a command that reads stdin gets end-of-file rather than hanging", %{root: root} do
      {outcome, ms} = timed(fn -> run("cat", root, timeout: 2_000) end)

      assert outcome == {:ok, "bash: exit status 0, no output"}
      assert ms < 1_000
    end

    test "a root that is not a directory is refused before anything is spawned" do
      assert Bash.execute(%{"command" => "echo hi"}, Context.new(root: "/no/such/dir")) ==
               {:error, "bash: /no/such/dir is not a directory, so no command can be run there"}
    end

    test "a root that is a file is refused too", %{root: root} do
      path = write!(root, "afile.txt", "x")

      assert Bash.execute(%{"command" => "echo hi"}, Context.new(root: path)) ==
               {:error, "bash: #{path} is not a directory, so no command can be run there"}
    end

    # The flag is set on whatever process called Pea.Tool.run/3 — under the runner a
    # task of its own, here the test process — so leaving it on would change how every
    # later exit signal in this file is handled.
    test "trapping exits does not outlive the command", %{root: root} do
      refute Process.info(self(), :trap_exit) == {:trap_exit, true}

      assert {:ok, _} = run("echo hi", root)

      assert Process.info(self(), :trap_exit) == {:trap_exit, false}
    end
  end

  describe "execute/2, the byte cap" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "output at the cap is not truncated", %{root: root} do
      assert run("printf 'aaaaa'", root, max_output_bytes: 5) == {:ok, "aaaaa"}
    end

    # The end of the output is what is kept, and this is the assertion that says so: a
    # failing `mix test` or `npm run build` puts its error on its last lines, so keeping
    # the head shows a model the chatter and throws the failure away. The note carries
    # both numbers, in the form a truncated read uses.
    test "the tail survives and the head is dropped, and the note says how much", %{root: root} do
      assert {:ok, text} = run("printf '0123456789abcdefghij'", root, max_output_bytes: 10)
      assert shown(text) == "abcdefghij"
      assert text =~ Tool.truncation_note(10, 20, :last)
    end

    # A separate test from the one above, and mutation testing is what found it: output
    # printed at once arrives as *one* port message, so a cap applied per chunk passes
    # the test above unaided. Output dribbled out over many messages is what pins the
    # rolling window and the dropping of whole front chunks.
    test "the cap holds across messages, not just within one", %{root: root} do
      command = "for i in $(seq 1 20); do printf 'line%02d\\n' $i; sleep 0.02; done"

      assert {:ok, text} = run(command, root, max_output_bytes: 21)
      assert shown(text) == "line18\nline19\nline20\n"
      assert text =~ "showing the last 21 of 140 bytes"
    end

    # The claim the cap rests on: it bounds what is shown, not the command. A
    # `mix deps.get` abandoned halfway through for printing too much is a worse outcome
    # than a shortened log — so the noisy command still finishes, and still succeeds.
    test "a command past the cap runs to completion", %{root: root} do
      assert {:ok, _} =
               run("printf 'a%.0s' $(seq 1 400); echo done > finished.txt", root,
                 max_output_bytes: 10
               )

      assert File.read!(Path.join(root, "finished.txt")) == "done\n"
    end

    # The byte cut lands mid-line, so the shown output starts at the next line.
    test "the shown output starts at a line", %{root: root} do
      assert {:ok, text} = run("seq 1 100", root, max_output_bytes: 9)

      assert shown(text) == "99\n100\n"
      assert text =~ "showing the last 7 of 292 bytes"
    end

    test "a single line is cut where the cap lands", %{root: root} do
      assert {:ok, text} = run("printf 'aaaaaaaaaa\\n'", root, max_output_bytes: 5)

      assert shown(text) == "aaaa\n"
      assert text =~ "showing the last 5 of 11 bytes"
    end

    test "the default cap is 64 KiB", %{root: root} do
      assert {:ok, text} = run("head -c 70000 /dev/zero | tr '\\0' a", root)
      assert byte_size(shown(text)) == 65_536
      assert text =~ "showing the last 65536 of 70000 bytes"
    end
  end

  describe "execute/2, the spill file" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # What makes truncation cost the agent nothing: being shown a fragment is fine when
    # the whole of it is one `grep` away, so the file has to be byte-exact — and the
    # path is where a model goes for what it was not shown.
    test "the whole of the output is on disk, byte for byte", %{root: root} do
      assert {:ok, text} = run("seq 1 20000", root, max_output_bytes: 20)

      path = spill_path(text)
      assert File.read!(path) == elem(System.cmd("seq", ["1", "20000"]), 0)
      assert String.ends_with?(File.read!(path), shown(text))
      refute text =~ "could not be written"
    end

    # The window is trimmed only once a cap is exceeded, so the moment the file opens is
    # the last moment the window still holds every byte — which is what makes the first
    # write the whole of the output rather than whatever survived a trim.
    test "output from before the cap was exceeded is in the file too", %{root: root} do
      command = "for i in $(seq 1 20); do printf 'line%02d\\n' $i; sleep 0.02; done"

      assert {:ok, text} = run(command, root, max_output_bytes: 21)
      contents = File.read!(spill_path(text))

      assert String.starts_with?(contents, "line01\n")
      assert byte_size(contents) == 140
    end

    # The handle only exists once there is something to recover. A quiet command writes
    # nothing, so a session's tmp directory does not fill up with empty logs.
    test "a command that fits under the cap writes no file", %{root: root} do
      assert run("echo hi", root) == {:ok, "hi\n"}

      refute File.exists?(Path.join(root, "spill"))
    end

    # Named after the call, so an agent retrying the same tool call overwrites its own
    # file rather than leaving one behind per attempt.
    test "a retried call reuses its own path", %{root: root} do
      opts = [max_output_bytes: 4, context: [session_id: "sess_1", tool_call_id: "call_1"]]

      assert {:ok, first} = run("echo one; seq 1 5", root, opts)
      assert {:ok, second} = run("echo two; seq 1 5", root, opts)

      assert spill_path(first) == spill_path(second)
      assert Path.basename(spill_path(first)) == "bash-sess_1-call_1.log"
      assert File.read!(spill_path(second)) == "two\n1\n2\n3\n4\n5\n"
    end

    test "the default directory is /tmp/pea in the env", %{root: root} do
      opts = [
        max_output_bytes: 4,
        output_dir: nil,
        context: [session_id: "sess_default", tool_call_id: "call_default"]
      ]

      assert {:ok, text} = run("seq 1 100", root, opts)
      path = spill_path(text)

      on_exit(fn -> File.rm(path) end)

      assert path == "/tmp/pea/bash-sess_default-call_default.log"
      assert File.read!(path) == Enum.map_join(1..100, &"#{&1}\n")
    end

    # Turning a working `mix deps.get` into an error result because the disk is full is
    # the wrong trade, and it is the same judgement the caps themselves make. The note
    # says why, so the model knows there is nothing to go and read.
    test "a file that could not be written is a note on a successful command", %{root: root} do
      write!(root, "blocked", "not a directory")

      assert {:ok, text} = run("seq 1 100", root, max_output_bytes: 4, output_dir: "blocked/sub")

      assert shown(text) == "100\n"
      assert text =~ "could not be written to #{root}/blocked/sub/bash-"
      assert text =~ "not a directory"
    end
  end

  describe "execute/2, output that is not UTF-8" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # Pea.Tool.Read refuses a binary file outright, which is right for a file and
    # wrong here: one stray byte in a 60 KB build log would throw the log away. So the
    # bytes are replaced and *counted*, and the count is what tells a model whether the
    # output is trustworthy.
    test "an invalid byte is replaced and counted", %{root: root} do
      assert run("printf 'a\\x80b'", root) ==
               {:ok, "a�b\n... 1 byte(s) of output were not valid UTF-8 and were replaced ...\n"}
    end

    test "several invalid bytes are counted one apiece", %{root: root} do
      assert {:ok, text} = run("printf 'a\\x80\\x81b\\xffc'", root)
      assert shown(text) == "a��b�c"
      assert text =~ "3 byte(s) of output were not valid UTF-8"
    end

    test "output that is entirely binary still comes back as text", %{root: root} do
      assert {:ok, text} = run("printf '\\x80\\x81\\x82'", root)
      assert shown(text) == "���"
      assert text =~ "3 byte(s) of output were not valid UTF-8"
      assert String.valid?(text)
    end

    # Keeping the tail puts the cap's own cut at the front, where the leading
    # continuation bytes are stripped and counted as nothing: the command did not emit a
    # bad byte, this tool cut a good one in half.
    test "a character cut in half by the cap is dropped, not replaced", %{root: root} do
      assert {:ok, text} = run("printf '日日日'", root, max_output_bytes: 4)
      assert shown(text) == "日"
      assert text =~ "showing the last 3 of 9 bytes"
      refute text =~ "were not valid UTF-8"
    end

    # The other end of the output is the command's own last byte, so a sequence left
    # unfinished there is corruption rather than this tool's doing. Pea.Tool.Read keeps
    # a head and draws the same distinction at the other end.
    test "a sequence the command left unfinished is replaced and counted", %{root: root} do
      assert {:ok, text} = run("printf 'a\\xe6\\x97'", root)
      assert shown(text) == "a�"
      assert text =~ "2 byte(s) of output were not valid UTF-8"
    end
  end

  describe "execute/2, the timeout" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "a command over its deadline is killed, and says what was killed as well as when",
         %{root: root} do
      {outcome, ms} = timed(fn -> run("sleep 5", root, timeout: 300) end)

      assert outcome ==
               {:error, "bash: killed after 300ms, along with anything it started\n"}

      assert ms < 3_000
    end

    test "whatever it printed before the deadline is kept", %{root: root} do
      assert run("echo before; sleep 5", root, timeout: 300) ==
               {:error, "bash: killed after 300ms, along with anything it started\nbefore\n"}
    end

    # The argument, doing what the host option does. This is the whole point of it: a
    # model that knows its suite is slow can say so per call.
    test "the model's deadline is honoured", %{root: root} do
      assert {:error, text} = run("sleep 5", root, timeout_ms: 300)
      assert text =~ "killed after 300ms"
    end

    test "the model's deadline wins over the session's", %{root: root} do
      assert {:error, text} = run("sleep 5", root, timeout_ms: 300, timeout: 60_000)
      assert text =~ "killed after 300ms"
    end

    # Clamped and *said*, so the model can shorten its own work rather than asking again
    # for the same thing.
    test "a deadline over the ceiling is clamped and reported", %{root: root} do
      assert {:ok, text} = run("echo hi", root, timeout_ms: 999_999, context: in_time(10_000))

      assert shown(text) == "hi\n"
      assert [_, ms] = Regex.run(~r/the timeout was reduced to (\d+)ms/, text)
      assert String.to_integer(ms) in 7_000..8_000
    end

    # One rule, whichever side asked. A host's `{Pea.Tool.Bash, timeout: 600_000}` would
    # otherwise put the command past the runner's untrappable kill just as surely as
    # a model's argument would.
    test "the ceiling applies to the session's deadline too", %{root: root} do
      assert {:ok, text} = run("echo hi", root, timeout: 999_999, context: in_time(10_000))

      assert text =~ "the timeout was reduced to"
    end

    test "a deadline under the ceiling is not reported as clamped", %{root: root} do
      assert run("echo hi", root, timeout_ms: 5_000, context: in_time(10_000)) ==
               {:ok, "hi\n"}
    end

    test "with no deadline there is no ceiling", %{root: root} do
      assert run("echo hi", root, timeout_ms: 999_999) == {:ok, "hi\n"}
    end

    # Too close to the deadline to fit the cleanup: the command is still this tool's to
    # kill, at once, and the reply is its own.
    test "a deadline with no room left kills the command at once", %{root: root} do
      assert {:error, text} = run("sleep 5", root, context: in_time(0))

      assert text =~ "killed after 1ms"
      assert text =~ "the timeout was reduced to 1ms"
    end

    # The absolute deadline, which is the whole reason this tool tracks one: a per-
    # receive `after` is reset by every message, so a command printing a line every
    # 50 ms would keep its timeout alive forever while never finishing.
    test "a chatty command still hits its deadline", %{root: root} do
      {outcome, ms} = timed(fn -> run(chatty(), root, timeout: 400) end)

      assert {:error, text} = outcome
      assert text =~ "killed after 400ms"
      assert ms < 3_000
    end

    # The load-bearing half of the kill, measured before it was written: killing only
    # the shell leaves its children running, and the grandchild here goes on to write
    # its file a second after Pea has reported a timeout. Killing the process *group*
    # is what stops it. The whole suite passing is also the evidence that the negative
    # pid was the child's group and not the beam's.
    # The marker is a bare filename rather than an interpolated path because the
    # command runs in the root already — and because ExUnit builds :tmp_dir out of the
    # test's own name, so a test named with an apostrophe hands the shell an unbalanced
    # quote. Found the hard way, one test name ago.
    test "the children of a command are killed with it", %{root: root} do
      marker = Path.join(root, "grandchild.txt")
      command = "bash -c 'sleep 1; echo alive > grandchild.txt' &\nwait"

      assert {:error, text} = run(command, root, timeout: 300)
      assert text =~ "killed after"

      Process.sleep(1_500)

      refute File.exists?(marker)
    end

    test "a command finishing just inside its deadline is not a timeout", %{root: root} do
      assert run("echo quick", root, timeout: 5_000) == {:ok, "quick\n"}
    end

    # Nothing is left for the *next* tool call to receive. A stray {port, {:data, _}} in
    # the mailbox would be read by whatever runs next in this process — under
    # Pea.Tool.Runner, another tool's execute/2 — and the {:EXIT, port, :normal} a
    # linked port sends its trapping owner is now in the same category.
    test "no port messages are left behind, either way", %{root: root} do
      assert {:ok, _} = run("echo hello", root)
      refute_receive {_port, _}, 200
      refute_receive {:EXIT, _, _}, 10

      assert {:error, _} = run(chatty(), root, timeout: 300)

      # Waiting for the killed group's exit report rather than racing it. Checking the
      # mailbox the instant the timeout returns passes either way — mutation testing
      # caught that: the signal has been sent but the report has not arrived yet, so
      # dropping the reap looked fine.
      refute_receive {_port, _}, 300
      refute_receive {:EXIT, _, _}, 10
    end
  end

  describe "execute/2, an interrupted turn" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # The chain Pea.interrupt/1 already has: the batch task dies, its per-batch
    # supervisor shuts each call down with a *trappable* Process.exit(pid, :shutdown),
    # and this is the tool being on the other end of it. Without the trap the command
    # would go on running with nobody reading its output.
    test "a shutdown kills the command and its children", %{root: root} do
      marker = Path.join(root, "grandchild.txt")
      command = "bash -c 'sleep 1; echo alive > grandchild.txt' &\nwait"
      pid = elsewhere(command, root)
      ref = Process.monitor(pid)

      Process.sleep(200)
      Process.exit(pid, :shutdown)

      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 2_000

      Process.sleep(1_500)

      refute File.exists?(marker)
    end

    # Nothing is left to return a value to, so the process exits with the reason it was
    # handed — which keeps its own reason honest and, under Task.Supervised, is re-raised
    # without a crash report.
    test "the reason the process exits with is the reason it was sent", %{root: root} do
      pid = elsewhere(chatty(), root)
      ref = Process.monitor(pid)

      Process.sleep(200)
      Process.exit(pid, :because)

      assert_receive {:DOWN, ^ref, :process, ^pid, :because}, 2_000
    end

    # A port is linked to its owner, so a trapping owner gets an {:EXIT, port, :normal}
    # on every command that finishes — including from the ports System.cmd/3 opens.
    # Reading one of those as a shutdown would abandon the command that came after it.
    test "a finished command's own port exit is not mistaken for a shutdown", %{root: root} do
      for _ <- 1..5 do
        assert run("echo hi", root) == {:ok, "hi\n"}
      end
    end
  end

  describe "execute/2, output while it runs" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, watched: [context: [progress: self(), tool_call_id: "call_1"]]}
    end

    test "a watched command's output arrives before its result", %{root: root, watched: watched} do
      assert run("echo one; sleep 0.3; echo two", root, watched) == {:ok, "one\ntwo\n"}

      assert_received {:pea_tool, "call_1", {:output, "one\n"}}
      assert_received {:pea_tool, "call_1", {:output, "two\n"}}
    end

    test "a context with nowhere to report says nothing", %{root: root} do
      assert {:ok, _} = run("echo one", root)

      refute_received {:pea_tool, _, _}
    end

    # The stream is for a display, so what it carries has to be displayable: every chunk
    # is valid UTF-8 on its own, and appending them all gives back what the command
    # wrote.
    test "chunks are valid on their own and complete together", %{root: root, watched: watched} do
      command = "for i in $(seq 1 10); do printf 'ok %s 日\\n' $i; sleep 0.05; done"

      assert {:ok, output} = run(command, root, watched)

      chunks = drain("call_1")

      assert Enum.all?(chunks, &String.valid?/1)
      assert IO.iodata_to_binary(chunks) == output
    end

    # Coalesced at 100 ms, because every chunk is a copy into the session and one per
    # subscriber. A command printing a line at a time is ten messages a second rather
    # than hundreds.
    test "many small writes are merged into few messages", %{root: root, watched: watched} do
      command = "for i in $(seq 1 40); do printf 'line %s\\n' $i; sleep 0.01; done"

      assert {:ok, output} = run(command, root, watched)

      chunks = drain("call_1")

      assert length(chunks) < 20
      assert IO.iodata_to_binary(chunks) == output
    end

    test ":progress_interval sets how long output is held", %{root: root, watched: watched} do
      opts = Keyword.put(watched, :progress_interval, 1_000)

      assert {:ok, "one\ntwo\n"} = run("echo one; sleep 0.3; echo two", root, opts)

      assert drain("call_1") == ["one\ntwo\n"]
    end

    # What is streamed is what the command wrote, and the result is what the model
    # reads: the caps apply to one and not the other, which is why the ToolResult is the
    # record and the stream is a progress display.
    test "the stream is not capped the way the result is", %{root: root, watched: watched} do
      opts = Keyword.put(watched, :max_output_bytes, 4)

      assert {:ok, text} = run("echo one; sleep 0.3; echo two", root, opts)
      assert shown(text) == "two\n"

      assert IO.iodata_to_binary(drain("call_1")) == "one\ntwo\n"
    end
  end

  describe "execute/2, every note at once" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    # The command's own output first, so a model reading a long log is not hunting for
    # it, and every note after it in a fixed order: bytes, the spill file, the replaced
    # bytes, the clamped deadline.
    test "output first, then the notes in order", %{root: root} do
      command = "seq 1 100; printf 'a\\x80'"

      assert {:ok, text} =
               run(command, root,
                 max_output_bytes: 9,
                 timeout_ms: 999_999,
                 context: in_time(10_000)
               )

      assert String.starts_with?(text, "99\n100\na�\n")

      assert ["bytes", "/spill/bash-", "UTF-8", "reduced"] ==
               Enum.sort_by(["UTF-8", "bytes", "reduced", "/spill/bash-"], fn needle ->
                 :binary.match(text, needle) |> elem(0)
               end)
    end
  end

  describe "through Pea.Tool.run/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.expand(tmp_dir)

      {:ok, root: root, context: Context.new(root: root, tool_call_id: "call_1")}
    end

    test "a command's output reaches the model as a plain result", %{context: context} do
      result = Tool.run(Bash, %{"command" => "echo hi"}, context)

      assert result.tool_name == "bash"
      assert result.tool_call_id == "call_1"
      assert Message.text(result) == "hi\n"
      refute result.error?
    end

    # Pea.Tool's own moduledoc: a tool that ran fine and has bad news is an error
    # result, not an exception.
    test "a command that fails is an error result the model can act on", %{context: context} do
      result = Tool.run(Bash, %{"command" => "ls /no/such/dir"}, context)

      assert result.error?
      assert Message.text(result) =~ "bash: exit status"
      assert Message.text(result) =~ "No such file or directory"
    end

    test "a timeout reaches the model as an error result", %{context: context} do
      context = %{context | opts: [timeout: 300]}

      result = Tool.run(Bash, %{"command" => "sleep 5"}, context)

      assert result.error?
      assert Message.text(result) =~ "killed after 300ms"
    end

    test "the model's own deadline survives the whole pipeline", %{context: context} do
      result = Tool.run(Bash, %{"command" => "sleep 5", "timeout_ms" => 300}, context)

      assert result.error?
      assert Message.text(result) =~ "killed after 300ms"
    end

    test "a deadline of the wrong shape is refused before anything runs", %{context: context} do
      result = Tool.run(Bash, %{"command" => "echo hi", "timeout_ms" => "300"}, context)

      assert result.error?
      assert Message.text(result) =~ ~s("timeout_ms": value is not of type integer)
    end

    test "the other tools' missing directory is this tool's to make", %{
      root: root,
      context: context
    } do
      result = Tool.run(Bash, %{"command" => "mkdir -p deep/nested"}, context)

      refute result.error?
      assert File.dir?(Path.join(root, "deep/nested"))
    end
  end

  describe "through Pea.Tool.call/3, for a script" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "output is data with the exit code", %{root: root} do
      assert script(%{"command" => "echo hello"}, root) ==
               {:ok,
                %{
                  "output" => "hello\n",
                  "exit_code" => 0,
                  "truncated" => false,
                  "full_output_path" => nil
                }}
    end

    test "a command with no output is an empty string", %{root: root} do
      assert {:ok, %{"output" => "", "exit_code" => 0}} = script(%{"command" => "true"}, root)
    end

    test "a non-zero exit is data, not an error", %{root: root} do
      assert {:ok, %{"output" => "boom\n", "exit_code" => 3}} =
               script(%{"command" => "echo boom; exit 3"}, root)
    end

    test "a timeout is an error", %{root: root} do
      assert {:error, "bash: killed after 50ms" <> _} =
               script(%{"command" => "sleep 5", "timeout_ms" => 50}, root)
    end

    test "a background command is an error", %{root: root} do
      assert script(%{"command" => "sleep 5", "background" => true}, root) ==
               {:error, "bash: a script cannot start a background task"}
    end

    test "output over the cap keeps the tail and names the whole file", %{root: root} do
      assert {:ok, data} =
               script(%{"command" => "seq 1 20000"}, root, codemode_max_output_bytes: 20)

      assert %{"truncated" => true, "exit_code" => 0, "full_output_path" => path} = data
      assert String.ends_with?(data["output"], "19999\n20000\n")
      assert byte_size(data["output"]) <= 20
      assert File.read!(path) == elem(System.cmd("seq", ["1", "20000"]), 0)
    end

    test "the default cap is 1 MiB, not the model's", %{root: root} do
      command = "head -c 1048576 /dev/zero | tr '\\0' a"

      assert {:ok, %{"truncated" => false, "output" => output}} =
               script(%{"command" => command}, root)

      assert byte_size(output) == 1_048_576

      assert {:ok, %{"truncated" => true}} =
               script(%{"command" => command <> "; echo"}, root)
    end

    test "a file that could not be written leaves no path", %{root: root} do
      write!(root, "blocked", "not a directory")

      assert {:ok, %{"truncated" => true, "full_output_path" => nil, "output" => "100\n"}} =
               script(%{"command" => "seq 1 100"}, root,
                 codemode_max_output_bytes: 4,
                 output_dir: Path.join(root, "blocked/sub")
               )
    end

    test "the model's cap is untouched by the script's", %{root: root} do
      assert {:ok, text} =
               run("seq 1 100", root, max_output_bytes: 4, codemode_max_output_bytes: 1_000)

      assert shown(text) == "100\n"
    end
  end

  # A command that prints often enough to reset any per-message timeout, which is what
  # the absolute deadline is tested against.
  defp chatty, do: "while true; do echo tick; sleep 0.05; done"

  # A run in a process of its own, which is what an exit signal needs to be aimed at:
  # sending one to the test process would take the test with it.
  defp elsewhere(command, root) do
    spawn(fn -> run(command, root, timeout: 10_000) end)
  end

  defp drain(id, acc \\ []) do
    receive do
      {:pea_tool, ^id, {:output, chunk}} -> drain(id, [chunk | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The command's own output, which is everything before the first note. Every note
  # opens with the elision marker, and the commands here never print one themselves.
  defp shown(text), do: text |> String.split("\n... ", parts: 2) |> hd()

  defp spill_path(text) do
    [_, path] = Regex.run(~r/the whole of the output is in (.+?) \.\.\.\n/, text)

    path
  end

  # The spill directory defaults into the test's own tmp_dir rather than the system's,
  # so a suite that truncates a lot does not leave logs behind in /tmp. `output_dir: nil`
  # is how the one test of the real default opts out. A `:timeout_ms` is the model's
  # argument and goes in the call, present or nil as given; everything else is the host's
  # and goes on the context.
  defp refused(root, arguments) do
    result = Tool.run(Bash, arguments, Context.new(root: root, tool_call_id: "c1"))
    assert result.error?
    Message.text(result)
  end

  defp script(arguments, root, opts \\ []) do
    opts = Keyword.put_new(opts, :output_dir, Path.join(root, "spill"))
    Tool.call(Bash, arguments, Context.new(root: root, tool_call_id: "c1-1", opts: opts))
  end

  defp in_time(ms), do: [deadline: System.monotonic_time(:millisecond) + ms]

  describe "execute/2, in an env" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      {:ok, root: Path.expand(tmp_dir)}
    end

    test "the command runs in the context's env, in the root", %{root: root} do
      env = TestEnv.new(root, test: self())

      assert run("pwd", root, context: [env: env]) == {:ok, root <> "\n"}
      assert_received {:env_run, "bash /tmp/pea/cmd-" <> _, ^root}
    end

    test "a timeout kills through the env", %{root: root} do
      env = TestEnv.new(root, test: self())

      assert {:error, "bash: killed after 200ms" <> _} =
               run("sleep 30", root, timeout_ms: 200, context: [env: env])

      assert_received {:env_kill, handle} when is_pid(handle)
    end

    test "the spill file is written in the env", %{root: root} do
      env = TestEnv.new(root, test: self())
      opts = [max_output_bytes: 4, context: [env: env]]

      assert {:ok, text} = run("seq 1 100; sleep 0.2; seq 1 100", root, opts)
      path = spill_path(text)

      assert_received {:env_write, ^path}
      assert_received {:env_append, ^path}
    end

    test "a command the env refuses is an error", %{root: root} do
      env = TestEnv.new(root, refuse: "no holder")

      assert run("echo hi", root, context: [env: env]) == {:error, "bash: no holder"}
    end
  end

  defp run(command, root, opts \\ []) do
    {fields, opts} = Keyword.pop(opts, :context, [])
    {dir, opts} = Keyword.pop(opts, :output_dir, "spill")

    arguments =
      if Keyword.has_key?(opts, :timeout_ms),
        do: %{"command" => command, "timeout_ms" => Keyword.fetch!(opts, :timeout_ms)},
        else: %{"command" => command}

    opts = Keyword.delete(opts, :timeout_ms)
    opts = if dir, do: Keyword.put(opts, :output_dir, Path.join(root, dir)), else: opts
    context = Context.new([root: root, opts: opts] ++ fields)

    Bash.execute(arguments, context)
  end
end
