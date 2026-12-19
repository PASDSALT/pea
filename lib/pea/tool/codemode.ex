defmodule Pea.Tool.Codemode do
  @name "codemode"

  # Milliseconds before the context's deadline when a run stops, so the tool returns
  # its own result before the runner kills it.
  @reserve 1_000

  @options [
    runtime: [
      type: {:or, [:atom, {:tuple, [:atom, :keyword_list]}]},
      required: true,
      doc:
        "The codemode runtime that runs scripts, as `Pea.Codemode.Client.start/2` takes it. " <>
          "A module, or a module and its options."
    ],
    shared: [
      type: {:list, :any},
      default: [],
      doc:
        "Tools the model and scripts both call, as `t:Pea.Tool.t/0`. " <>
          "The tool description lists each one on a single line."
    ],
    exclusive: [
      type: {:list, :any},
      default: [],
      doc:
        "Tools only scripts call, as `t:Pea.Tool.t/0`. " <>
          "The tool description includes each one's description and input schema."
    ],
    timeout_ms: [
      type: :pos_integer,
      doc:
        "Milliseconds the codemode runtime allows each request. " <>
          "Defaults to the `Pea.Codemode.Client` default."
    ],
    memory_mb: [
      type: :pos_integer,
      doc:
        "Megabytes the codemode runtime allows the VM. " <>
          "Defaults to the `Pea.Codemode.Client` default."
    ]
  ]

  @moduledoc """
  Runs a JavaScript script that calls other tools.

  The model sends the body of an async function. The script calls tools as
  `await tools.read({path: "mix.exs"})`. Only what the script prints and returns
  goes back to the model.

  ## Options

  Pass options with the tool. `:runtime` is required.

      {Pea.Tool.Codemode,
       runtime: Pea.Codemode.QuickJS,
       shared: [Pea.Tool.Read],
       exclusive: [{Pea.Tool.Bash, timeout: 60_000}]}

  #{NimbleOptions.docs(@options)}

  ## Examples

      context = Pea.Tool.Context.new(tool_call_id: "c1", opts: opts)

      Pea.Tool.Codemode.execute(%{"code" => ~S'''
        const {content} = await tools.read({path: "mix.exs"})
        console.log(content.split("\\n").length)
      '''}, context)
      #=> {:ok, "Script completed\\n42"}

      Pea.Tool.Codemode.execute(%{"code" => "await tools.read({path: 'nope'})"}, context)
      #=> {:error, "Script failed\\nScript error:\\nError: read: /app/nope: no such file or directory\\n    at <eval> (<input>:1:7)"}

  ## Nested calls

  Each nested call runs `Pea.Tool.call/3` with `context.caller` set to `:codemode`
  and `context.tool_call_id` set to `<codemode call id>-<n>`. Calls to `:parallel`
  tools overlap. A call to a `:sequential` tool runs alone, in the order the
  script made it.

  ## Limits

  The run stops one second before the context's `deadline`. Calls still running
  when the script ends are stopped.

  See [How to batch tool calls with codemode](how-to-batch-tool-calls-with-codemode.md).
  """

  @behaviour Pea.Tool

  alias Pea.API.ToolDecl
  alias Pea.Codemode.Client
  alias Pea.Codemode.TypeScript
  alias Pea.Tool
  alias Pea.Tool.Context

  @description """
  Run JavaScript that calls other tools. The input is the body of an async function. \
  Top-level `await` and `return` work. There is no file system, network, timers, or \
  modules outside the tools below.

  Globals:
  - `await tools.<name>({...args})` resolves to the tool's result and rejects with an \
  Error when the tool fails. Run independent calls together with `Promise.all`.
  - `console.log(...)` adds output. A returned value is added last.
  - `exit()` ends the script.
  - `ALL_TOOLS` lists each tool's name and description.

  Only the output reaches you. Tool results you don't print stay out of the \
  conversation.\
  """

  @tools_header "Tools:\nThe types below are TypeScript notation. Scripts are plain JavaScript."

  @identifier ~r/^[A-Za-z_$][A-Za-z0-9_$]*$/

  @impl Pea.Tool
  def spec(opts) do
    ToolDecl.new(@name, description(shared(opts), exclusive(opts)), %{
      "type" => "object",
      "properties" => %{
        "code" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "JavaScript source. Not JSON, no code fence."
        }
      },
      "required" => ["code"]
    })
  end

  @impl Pea.Tool
  def options, do: @options

  @doc """
  Returns `:sequential`.
  """
  @impl Pea.Tool
  def execution_mode, do: :sequential

  @doc """
  Runs `"code"` and returns its output.

  Returns `{:ok, text}` for a script that finishes. Returns `{:error, text}` for
  a script that throws, a codemode runtime that fails, or a run past the
  deadline. The text starts with `Script completed` or `Script failed` and keeps
  the output so far.
  """
  @impl Pea.Tool
  def execute(%{"code" => code}, %Context{} = context) do
    case Keyword.fetch(context.opts, :runtime) do
      {:ok, runtime} -> start(runtime, code, context)
      :error -> {:error, "#{@name}: no :runtime configured"}
    end
  end

  defp start(runtime, code, context) do
    limits = Keyword.take(context.opts, [:timeout_ms, :memory_mb])

    case Client.start(runtime, limits) do
      {:ok, client} -> run(client, code, context)
      {_tag, text} -> {:error, "#{@name}: #{text}"}
    end
  end

  defp run(client, code, context) do
    tools = context.opts |> callable() |> Map.new(&{Tool.name(&1), &1})
    {:ok, supervisor} = Task.Supervisor.start_link()

    state = %{
      client: client,
      context: context,
      supervisor: supervisor,
      tools: tools,
      queue: :queue.new(),
      running: %{},
      output: []
    }

    arg = %{"code" => code, "tools" => listing(tools)}

    try do
      client |> Client.call("start", arg) |> handle(state)
    after
      Supervisor.stop(supervisor)
      Client.stop(client)
    end
  end

  # A script can't start another script.
  defp callable(opts), do: shared(opts) ++ exclusive(opts)

  defp shared(opts), do: opts |> Keyword.get(:shared, []) |> without_self()
  defp exclusive(opts), do: opts |> Keyword.get(:exclusive, []) |> without_self()

  defp without_self(tools), do: Enum.reject(tools, &(Tool.module(&1) == __MODULE__))

  defp listing(tools) do
    for {name, tool} <- Enum.sort(tools) do
      %{"name" => name, "description" => Tool.spec(tool).description}
    end
  end

  ## The loop
  #
  # Each codemode runtime response is a list of events. Calls join the queue and
  # outputs join the output. A `done` ends the run. Otherwise the loop starts what
  # the queue allows and waits for the next task to finish, then settles it.

  defp handle({:ok, events}, state) when is_list(events) do
    case Enum.reduce_while(events, state, &event/2) do
      {:done, done, state} -> finish(done, state)
      state -> state |> dispatch() |> await()
    end
  end

  defp handle({:ok, other}, state),
    do:
      failed(state, "the codemode runtime returned #{JSON.encode!(other)}, not a list of events")

  defp handle({:error, text}, state), do: failed(state, text)
  defp handle({:trap, text}, state), do: failed(state, "the script was stopped: #{text}")

  defp event(%{"call" => %{"id" => id, "name" => name} = call}, state) do
    entry = {id, name, Map.get(call, "args", %{})}
    {:cont, %{state | queue: :queue.in(entry, state.queue)}}
  end

  defp event(%{"output" => %{"text" => text}}, state),
    do: {:cont, %{state | output: [text | state.output]}}

  defp event(%{"done" => done}, state), do: {:halt, {:done, done, state}}

  # Start calls from the front of the queue until one has to wait. A sequential call
  # waits for every running call. Any call waits for a running sequential one.
  defp dispatch(state) do
    case :queue.peek(state.queue) do
      {:value, {_id, name, _args} = entry} ->
        mode = mode(state.tools[name])

        if startable?(mode, state) do
          state = %{state | queue: :queue.drop(state.queue)}
          state |> spawn_call(entry, mode) |> dispatch()
        else
          state
        end

      :empty ->
        state
    end
  end

  defp mode(nil), do: :parallel
  defp mode(tool), do: Tool.module(tool).execution_mode()

  defp startable?(:sequential, state), do: map_size(state.running) == 0

  defp startable?(:parallel, state) do
    map_size(state.running) < System.schedulers_online() and
      not Enum.any?(state.running, fn {_ref, {_id, _name, mode}} -> mode == :sequential end)
  end

  defp spawn_call(state, {id, name, args}, mode) do
    tool = state.tools[name]
    context = nested(state.context, id, tool)

    task =
      Task.Supervisor.async_nolink(state.supervisor, fn -> call(tool, name, args, context) end)

    %{state | running: Map.put(state.running, task.ref, {id, name, mode})}
  end

  defp nested(context, id, tool) do
    %{
      context
      | tool_call_id: "#{context.tool_call_id}-#{id}",
        opts: if(tool, do: Tool.opts(tool), else: []),
        progress: nil
    }
  end

  defp call(nil, name, _args, _context), do: {:error, "no such tool: #{name}"}

  defp call(tool, _name, args, context) when is_map(args),
    do: Tool.call(Tool.module(tool), args, context)

  defp call(_tool, name, _args, _context), do: {:error, "#{name}: arguments must be an object"}

  defp await(%{running: running} = state) when map_size(running) == 0,
    do: failed(state, "the codemode runtime reported no tool call and no result")

  defp await(state) do
    receive do
      {ref, result} when is_map_key(state.running, ref) ->
        Process.demonitor(ref, [:flush])
        settle(state, ref, result)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(state.running, ref) ->
        {_id, name, _mode} = state.running[ref]
        settle(state, ref, {:error, "#{name} crashed: #{describe_exit(reason)}"})
    after
      remaining(state.context) -> failed(state, "the script ran past the tool call deadline")
    end
  end

  defp settle(state, ref, result) do
    {{id, _name, _mode}, running} = Map.pop(state.running, ref)
    state = %{state | running: running}

    payload =
      case result do
        {:ok, value} -> %{"id" => id, "ok" => true, "payload" => value}
        {:error, text} -> %{"id" => id, "ok" => false, "payload" => text}
      end

    state.client |> Client.call("settle", payload) |> handle(state)
  end

  defp remaining(%Context{deadline: nil}), do: :infinity

  defp remaining(%Context{deadline: deadline}),
    do: max(deadline - @reserve - System.monotonic_time(:millisecond), 0)

  defp describe_exit({exception, stacktrace})
       when is_exception(exception) and is_list(stacktrace),
       do: "#{inspect(exception.__struct__)}: #{Exception.message(exception)}"

  defp describe_exit(reason), do: inspect(reason)

  ## Results

  defp finish(%{"ok" => true} = done, state) do
    value = if Map.has_key?(done, "value"), do: [value_text(done["value"])], else: []
    {:ok, render("Script completed", Enum.reverse(state.output) ++ value)}
  end

  defp finish(%{"ok" => false, "error" => error}, state), do: failed(state, error)

  defp failed(state, error) do
    {:error, render("Script failed", Enum.reverse(state.output) ++ ["Script error:\n" <> error])}
  end

  defp render(header, lines), do: Enum.join([header | lines], "\n")

  # Strings as they are, everything else as JSON, as console.log shows them.
  defp value_text(value) when is_binary(value), do: value
  defp value_text(value), do: JSON.encode!(value)

  ## Description

  defp description([], []), do: @description

  defp description(shared, exclusive) do
    lines = if shared == [], do: [], else: [Enum.map_join(shared, "\n", &line/1)]
    sections = Enum.map(exclusive, &section/1)
    @description <> "\n\n" <> Enum.join([@tools_header | lines ++ sections], "\n\n")
  end

  # A shared tool's arguments are in its own declaration.
  defp line(tool) do
    %ToolDecl{name: name} = spec = Tool.spec(tool)
    "- `#{call(name)}(args)` takes the #{name} tool's arguments. Resolves to `#{returns(spec)}`."
  end

  defp section(tool) do
    %ToolDecl{name: name, description: description, input_schema: input} = spec = Tool.spec(tool)

    """
    ### #{call(name)}
    #{String.trim(description)}
    ```
    #{call(name)}(#{TypeScript.render(input)})
    resolves to #{returns(spec)}
    ```\
    """
  end

  defp call(name) do
    if Regex.match?(@identifier, name), do: "tools.#{name}", else: "tools[#{JSON.encode!(name)}]"
  end

  defp returns(%ToolDecl{output_schema: nil}), do: "string"
  defp returns(%ToolDecl{output_schema: output}), do: TypeScript.render(output)
end
