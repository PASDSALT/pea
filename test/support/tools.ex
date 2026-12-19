defmodule Pea.Test.Tools do
  @moduledoc """
  Tools that exist to exercise `Pea.Tool`'s own machinery.

  A mock is a noun here, as everywhere else in this codebase: these are real
  modules implementing a real behaviour, not a runtime patch. Each one is the
  smallest tool that reaches a particular path through `Pea.Tool.run/3` — a string
  for content, content blocks for content, a term that is neither, an `execute/2`
  that refuses, one that returns a shape the behaviour forbids, a tool that crashes —
  which `Pea.Tool.Read` cannot do, because it is careful not to raise and renders
  everything it returns.

  `Pea.Tool.Runner` uses most of these as well. `Crashing` is what a batch has to
  survive, and `Reporting`/`ReportingSequential` are how a test sees whether two
  tools really ran at the same time. `Weather` is the one that exists for a layer
  above: it answers the tool a real capture calls, so a session can run a whole
  tool turn against recorded bytes.
  """

  # Lexically scoped, so the nested modules below see them too.
  alias Pea.API.ToolDecl
  alias Pea.Tool.Context

  defmodule Echo do
    @moduledoc """
    Returns its `"text"` argument. The simplest tool there is: nothing to check, and
    a string to return, so `execute/2` is one line.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("echo", "Repeats its argument", %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string"}},
        "required" => ["text"]
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"text" => text}, _context), do: {:ok, text}
  end

  defmodule Blocks do
    @moduledoc "Returns content blocks rather than a string: the list branch of `result!/2`."

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("blocks", "Returns blocks", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: {:ok, [Pea.Content.text("in a block")]}
  end

  defmodule Picture do
    @moduledoc "Returns a text block and an image block."

    @behaviour Pea.Tool

    @png <<137, 80, 78, 71, 13, 10, 26, 10>>

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("picture", "Returns a picture", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context),
      do: {:ok, [Pea.Content.text("a picture"), Pea.Content.image(@png, "image/png")]}

    @spec png() :: binary()
    def png, do: @png
  end

  defmodule Unrenderable do
    @moduledoc """
    Its `execute/2` returns content a tool result cannot carry, which must raise
    rather than be inspected at a model.
    """

    @behaviour Pea.Tool

    # Same reason as `Crashing` and `Leaving`: execute/2 cannot return what the callback
    # promises, because returning what it forbids is the whole of its job.
    @dialyzer {:nowarn_function, execute: 2}

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("unrenderable", "Returns a map", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: {:ok, %{rows: 3}}
  end

  defmodule Failing do
    @moduledoc "Fails, in the sentence a model reads."

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("failing", "Always fails", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: {:error, "failing failed: nothing to be done"}
  end

  defmodule Counting do
    @moduledoc """
    Returns `%{"lines" => n}` to a script and `"n lines"` to a model, `n` being its
    `"lines"` argument. A `"lines"` that isn't an integer breaks its own output schema.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new(
        "counting",
        "Counts lines",
        %{"type" => "object", "properties" => %{"lines" => %{}}, "required" => ["lines"]},
        output_schema: %{
          "type" => "object",
          "properties" => %{"lines" => %{"type" => "integer"}},
          "required" => ["lines"]
        }
      )
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"lines" => lines}, %Context{caller: :codemode}), do: {:ok, %{"lines" => lines}}
    def execute(%{"lines" => lines}, %Context{caller: :model}), do: {:ok, "#{lines} lines"}
  end

  defmodule Data do
    @moduledoc "Returns its `\"data\"` argument as data. Declares no output schema."

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("data", "Returns data", %{
        "type" => "object",
        "properties" => %{"data" => %{"type" => "object"}},
        "required" => ["data"]
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"data" => data}, _context), do: {:ok, data}
  end

  defmodule BadOutputSchema do
    @moduledoc """
    Declares an output schema with a type JSON Schema does not have.

    `Pea.start_session/1` refuses it. Never run.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("bad_output_schema", "Declares a bad output schema", %{"type" => "object"},
        output_schema: %{"type" => "whole"}
      )
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: {:ok, ""}
  end

  defmodule Large do
    @moduledoc """
    Returns `"text"` repeated `"times"` times. Fails with it when `"error"` is true,
    and puts an image on each side of it when `"image"` is true.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("large", "Returns a lot of text", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"text" => text, "times" => times} = arguments, _context) do
      text = String.duplicate(text, times)
      tag = if arguments["error"], do: :error, else: :ok

      if arguments["image"] do
        image = Pea.Content.image(<<137, 80, 78, 71>>, "image/png")
        {tag, [image, Pea.Content.text(text), Pea.Content.text("!"), image]}
      else
        {tag, text}
      end
    end
  end

  defmodule BadShape do
    @moduledoc """
    Returns something the behaviour does not admit, chosen by its `"shape"` argument.

    `"three_tuple"` is an `execute/2` that grew a second return value, `"bare_error"`
    one returning `:error` where `{:error, content}` was meant. `{:ok, :a, :b}` is the
    interesting shape, because it starts with `:ok` and so is the one a `{:ok, _}`
    clause very nearly matches.

    It sends `{:executed, arguments}` to itself, so a test can assert the effect
    happened before the shape was refused.
    """

    @behaviour Pea.Tool

    # Same reason as `Crashing` and `Leaving`: execute/2 cannot return what the callback
    # promises, because returning what it forbids is the whole of its job.
    @dialyzer {:nowarn_function, execute: 2}

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("bad_shape", "Returns an unrecognised shape", %{"type" => "object"})
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"shape" => shape} = arguments, _context) do
      send(self(), {:executed, arguments})

      shape(shape)
    end

    # Exhaustive rather than a catch-all, so a test naming a shape this does not have
    # fails here instead of quietly getting `:error`.
    defp shape("three_tuple"), do: {:ok, :a, :b}
    defp shape("bare_error"), do: :error
  end

  defmodule Reporting do
    @moduledoc """
    Announces when it starts and finishes to a pid in `context.opts`, and waits for
    permission to finish when its arguments ask it to.

    Both are here because concurrency is not observable from a result. A batch that
    ran two tools at once and a batch that ran them one after the other return the
    same two results in the same order, so the only evidence is the order the tools
    themselves report — and the only *deterministic* evidence is two tools sitting
    inside `execute/2` at the same moment, which is what `"wait" => true` and a
    `{:tool_go, id}` from the test buy.

    Every message names `context.tool_call_id`, so a test also sees that the runner
    gave each call its own id rather than reusing one. `{:tool_started, id, pid}`
    carries the pid because the release has to reach the *tool's* mailbox: the tool
    runs in a task the runner spawned, and nothing the test holds knows that pid.

    Waiting has no deadline of its own. A test that never releases it is the timeout
    case: the tool is still inside `receive` when the runner gives up on it.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts),
      do: ToolDecl.new("reporting", "Reports what it is doing", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(arguments, context) do
      id = context.tool_call_id

      # No default reporter, and deliberately no nil clause: reporting *is* this tool,
      # so a context that forgot the pid should fail here rather than run silently and
      # leave the test waiting on a message nothing was ever going to send.
      reporter = Context.opt(context, :reporter, nil)

      send(reporter, {:tool_started, id, self()})
      if arguments["wait"], do: wait(id)
      send(reporter, {:tool_finished, id})

      {:ok, "reporting ran for #{id}"}
    end

    @doc """
    Blocks until the test sends `{:tool_go, id}`. Public because `Weather` waits the
    same way, and one `receive` means the two cannot disagree about the message.
    """
    @spec wait(String.t()) :: :ok
    def wait(id) do
      receive do
        {:tool_go, ^id} -> :ok
      end
    end
  end

  defmodule Trapping do
    @moduledoc """
    Traps exits and reports the signal that shut it down.

    `Pea.Tool.Bash` is the tool this stands in for: it traps exits so that an abandoned
    turn kills the shell rather than leaving it running with nobody reading its output.
    What that rests on is `Pea.Tool.Runner`'s per-batch supervisor terminating a call
    with a *trappable* `Process.exit(pid, :shutdown)`, and this tool is how that is
    asserted without a command and a process group in the picture.

    Like `Reporting`, it needs a `:reporter` and has no default: reporting is the whole
    of what it does.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts),
      do: ToolDecl.new("trapping", "Traps exits and says so", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, context) do
      id = context.tool_call_id
      reporter = Context.opt(context, :reporter, nil)

      # Restored the way the real tool restores it: a tool runs in whatever process
      # called `Pea.Tool.run/3`, and leaving the flag set changes how every later exit
      # signal in that process is handled.
      trapping? = Process.flag(:trap_exit, true)

      try do
        send(reporter, {:tool_started, id, self()})

        receive do
          {:EXIT, from, reason} when is_pid(from) ->
            send(reporter, {:tool_shutdown, id, reason})

            exit(reason)

          {:tool_go, ^id} ->
            send(reporter, {:tool_finished, id})

            {:ok, "trapping ran for #{id}"}
        end
      after
        Process.flag(:trap_exit, trapping?)
      end
    end
  end

  defmodule ReportingSequential do
    @moduledoc """
    `Reporting`, but `:sequential`.

    A second module rather than an option, because `execution_mode/0` takes no
    arguments — which is the whole reason the mode belongs to the tool rather than
    the call. `execute/2` delegates, so the two cannot report differently.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("reporting_sequential", "Reports, one at a time", %{"type" => "object"})
    end

    @impl Pea.Tool
    def execution_mode, do: :sequential

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(arguments, context), do: Reporting.execute(arguments, context)
  end

  defmodule Configured do
    @moduledoc """
    Reports the `:limit` option it was configured with, or `"default"`.

    What a tool carrying its own options buys, made observable: two of these under two
    names in one batch read one key and answer with different values, which a single
    list shared by the whole batch could not express. `Pea.Tool.Read` and
    `Pea.Tool.Edit` are the real pair that wanted it — both cap bytes, and each needs
    its own number.

    A default rather than a required option, so the bare-module form has something to
    answer with and the two forms can be compared.

    The declaration names the limit too, so a test can see the options reach `spec/1`.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(opts) do
      ToolDecl.new("configured", "Reports its :limit, #{Keyword.get(opts, :limit, "default")}", %{
        "type" => "object"
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, context) do
      {:ok, "limit: #{Context.opt(context, :limit, "default")}"}
    end
  end

  defmodule Deadline do
    @moduledoc """
    Reports how many milliseconds were left before its `context.deadline`, or
    `"none"`.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("deadline", "Reports the time left before its deadline", %{
        "type" => "object"
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, %Context{deadline: nil}), do: {:ok, "none"}

    def execute(_arguments, %Context{deadline: deadline}) do
      {:ok, Integer.to_string(deadline - System.monotonic_time(:millisecond))}
    end
  end

  defmodule ConfiguredPeer do
    @moduledoc """
    Answers as `Configured` does, under a second name, so one batch can hold both.

    A batch resolves calls by name, so two tools reading one option key have to be two
    modules. `execute/2` delegates, for the reason `ReportingSequential`'s does: the two
    cannot disagree about what they read.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts),
      do: ToolDecl.new("configured_peer", "Reports its :limit", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(arguments, context), do: Configured.execute(arguments, context)
  end

  defmodule BadSchema do
    @moduledoc """
    Declares a type JSON Schema does not have, so its schema cannot be built.

    `Pea.start_session/1` refuses it. Never run.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("bad_schema", "Declares a bad schema", %{
        "type" => "object",
        "properties" => %{"n" => %{"type" => "whole"}}
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: {:ok, ""}
  end

  defmodule EchoTwice do
    @moduledoc """
    Claims `Echo`'s name, and exists for nothing else.

    Two tools claiming one name is what `Pea.start_session/1` refuses, and a refusal
    needs a second claimant before it can be tested at all. Never run, so `execute/2`
    delegates rather than being written again.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("echo", "Repeats its argument", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(arguments, context), do: Echo.execute(arguments, context)
  end

  defmodule Leaving do
    @moduledoc """
    Leaves without raising: `exit/1` or `throw/1`, whichever its arguments ask for.

    Neither is a plausible way to write a tool, and both are plausible things for a
    library a tool calls to do. They exist because the three arrive at a runner as
    three different exit reasons — `{exception, stacktrace}`, `{{:nocatch, term},
    stacktrace}`, and the bare term — and a runner that only renders the first one
    puts an Erlang tuple in front of a model for the other two.
    """

    @behaviour Pea.Tool

    # Same reason as `Crashing`: execute/2 cannot return what the callback promises,
    # because leaving is the whole of its job.
    @dialyzer {:nowarn_function, execute: 2}

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("leaving", "Exits or throws", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"how" => "throw"}, _context), do: throw(:nowhere_to_go)
    def execute(_arguments, _context), do: exit(:no_thanks)
  end

  defmodule Launcher do
    @moduledoc """
    Starts a `Pea.Test.BackgroundTasks.Echo` task under the session it runs in and
    reports the id and the actions, the way `Pea.Tool.Bash` does with `background`.

    What it proves is that a tool's context carries the session: outside one, the
    start is refused and the refusal is the result.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("launch", "Start an echo task", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, context) do
      case Pea.BackgroundTask.start(context, Pea.Test.BackgroundTasks.Echo, []) do
        {:ok, id, actions} ->
          {:ok, "started #{id}. Actions: #{Pea.BackgroundTask.action_names(actions)}"}

        {:error, reason} ->
          {:error, "launch: #{inspect(reason)}"}
      end
    end
  end

  defmodule Weather do
    @moduledoc """
    Answers `get_weather`, which is the tool every committed tool capture calls.

    A session replaying one of those captures runs the tool the model actually asked
    for, and it can only do that if a module claims that name — otherwise the batch
    answers `"no such tool: get_weather"` and a test of the loop asserts the wrong
    thing. The forecast is invented. What is real is the provider having asked for it,
    and the request that goes out carrying the answer.

    ## A reporter makes it wait

    With a `:reporter` pid in the context's opts it announces itself and waits, the
    way `Reporting` does and for the same reason: a tool that has returned leaves no
    state to look at. A session's `:executing_tools` state, and the task carrying the
    batch, are only observable while a tool is still inside `execute/2`. The reporter
    arrives as this tool's own option — `tools: [{Weather, reporter: self()}]` — which
    is also how a session test reaches a tool's options at all.

    ## `:chunks` makes it report progress

    A list of binaries in the context's opts goes to `Pea.Tool.Context.progress/2` one
    at a time before the forecast is returned, which is what a session's
    `{:tool_output, _, _}` broadcast is tested against — without a real command and its
    timing. `Pea.Tool.Bash` is the tool that reports for real.
    """

    @behaviour Pea.Tool

    @impl Pea.Tool
    def spec(_opts) do
      ToolDecl.new("get_weather", "Get the current weather for a city.", %{
        "type" => "object",
        "properties" => %{"city" => %{"type" => "string", "minLength" => 1}},
        "required" => ["city"]
      })
    end

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(%{"city" => city}, context), do: {:ok, forecast(city, context)}

    defp forecast(city, context) do
      id = context.tool_call_id

      for chunk <- Context.opt(context, :chunks, []) do
        Context.progress(context, {:output, chunk})
      end

      if reporter = Context.opt(context, :reporter, nil) do
        send(reporter, {:tool_started, id, self()})
        Reporting.wait(id)
      end

      "#{city}: 14 degrees, raining"
    end
  end

  defmodule Crashing do
    @moduledoc """
    Raises. `Pea.Tool.run/3` must let it through, and `Pea.Tool.Runner` is what
    turns it into an error result.
    """

    @behaviour Pea.Tool

    # Dialyzer is right that this execute/2 never returns what the callback says it
    # returns — that is the whole of its job, and the alternative is a raise obscured
    # enough to fool the analysis, which would make the fixture lie about what it does.
    @dialyzer {:nowarn_function, execute: 2}

    @impl Pea.Tool
    def spec(_opts), do: ToolDecl.new("crashing", "Raises", %{"type" => "object"})

    @impl Pea.Tool
    def execution_mode, do: :parallel

    @impl Pea.Tool
    def options, do: []

    @impl Pea.Tool
    def execute(_arguments, _context), do: raise("tool blew up")
  end
end
