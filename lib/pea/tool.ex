defmodule Pea.Tool do
  @moduledoc """
  Behaviour and helpers for tools called by the model or codemode scripts.

      defmodule MyApp.Tool.Hostname do
        @behaviour Pea.Tool

        @impl true
        def spec(_opts) do
          Pea.API.ToolDecl.new("hostname", "Return this machine's hostname", %{"type" => "object"})
        end

        @impl true
        def options, do: []

        @impl true
        def execution_mode, do: :parallel

        @impl true
        def execute(_arguments, _context) do
          {:ok, hostname} = :inet.gethostname()
          {:ok, List.to_string(hostname)}
        end
      end

      {:ok, session} =
        Pea.start_session(
          tools: [MyApp.Tool.Hostname, {Pea.Tool.Read, max_bytes: 200_000}],
          model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
        )

  See [How to write a tool](how-to-write-a-tool.md).
  """

  require Logger

  alias Pea.API.ToolDecl
  alias Pea.Content
  alias Pea.Message
  alias Pea.Tool.Arguments
  alias Pea.Tool.Context

  @typedoc "A tool module, or a module with its options."
  @type t :: module() | {module(), keyword()}

  @typedoc "Arguments sent with a tool call."
  @type arguments :: %{optional(String.t()) => term()}

  @typedoc "Tool result content."
  @type content :: [Content.t()] | String.t()

  @typedoc "Structured JSON-encodable map (with string keys) returned to a codemode script."
  @type data :: %{optional(String.t()) => term()}

  @typedoc """
  Whether a tool can run in parallel within a tool batch.

  Side-effect-free tools return `:parallel`. Tools with side effects return
  `:sequential`; a single `:sequential` tool in a batch makes `Pea.Tool.Runner`
  run the entire batch sequentially.
  """
  @type execution_mode :: :parallel | :sequential

  @doc """
  Returns the `t:Pea.API.ToolDecl.t/0` describing the tool for `opts`.
  """
  @callback spec(opts :: keyword()) :: ToolDecl.t()

  @doc """
  Returns the `NimbleOptions` schema for the tool's options.
  """
  @callback options() :: NimbleOptions.schema()

  @doc "Returns whether calls to this tool can run in `:parallel` or `:sequential`."
  @callback execution_mode() :: execution_mode()

  @doc """
  Executes the tool call.

  `arguments` have already been validated and cast against the input schema from `c:spec/1`.
  """
  @callback execute(arguments(), Context.t()) ::
              {:ok, content() | data()} | {:error, content()}

  @doc """
  Runs one tool call and returns a `t:Pea.Message.ToolResult.t/0`.

  Validates `arguments` against the input schema from `c:spec/1` before calling
  `c:execute/2` (dropping top-level keys with `nil` values). If validation fails,
  returns an error `t:Pea.Message.ToolResult.t/0` without calling `c:execute/2`:

      result = Pea.Tool.run(Pea.Tool.Bash, %{"command" => ""}, context)
      result.error?
      #=> true
      Pea.Message.text(result)
      #=> "bash: invalid arguments:\n\"command\": value length must be at least 1 but is 0"
  """
  @spec run(module(), arguments(), Context.t()) :: Message.ToolResult.t()
  def run(tool, arguments, %Context{} = context) when is_atom(tool) and is_map(arguments) do
    tool_call_id = tool_call_id!(context)
    %ToolDecl{name: name, input_schema: schema} = tool.spec(context.opts)

    # Validate against the tool's input schema so execute/2 receives cast, valid arguments.
    case Arguments.validate(schema, arguments) do
      {:ok, arguments} ->
        {tag, content} = result!(tool, tool.execute(arguments, context))
        Message.tool_result(tool_call_id, name, content, error?: tag == :error)

      {:error, reason} ->
        Message.tool_result(tool_call_id, name, "#{name}: #{reason}", error?: true)
    end
  end

  @doc """
  Runs a tool call for a codemode script and returns `{:ok, data_or_text}` or `{:error, text}`.

  Sets `context.caller` to `:codemode` and validates `arguments` against the input
  schema from `c:spec/1`.

  When `c:execute/2` returns `{:ok, map}`, `map` is validated against the tool's
  `output_schema` (if set); a mismatch logs a warning and returns `{:error, reason}`.
  When `c:execute/2` returns content blocks, text blocks are concatenated into a
  single string and image blocks are dropped.

      context = Pea.Tool.Context.new(tool_call_id: "c1-1")

      Pea.Tool.call(Pea.Tool.Read, %{"path" => "mix.exs"}, context)
      #=> {:ok, "defmodule Pea.MixProject do\n..."}

      Pea.Tool.call(Pea.Tool.Read, %{}, context)
      #=> {:error, "read: invalid arguments:\nproperty 'path' is required"}
  """
  @spec call(module(), arguments(), Context.t()) ::
          {:ok, data() | String.t()} | {:error, String.t()}
  def call(tool, arguments, %Context{} = context) when is_atom(tool) and is_map(arguments) do
    _ = tool_call_id!(context)
    context = %{context | caller: :codemode}
    %ToolDecl{name: name, input_schema: schema} = spec = tool.spec(context.opts)

    case Arguments.validate(schema, arguments) do
      {:ok, arguments} ->
        tool |> data!(tool.execute(arguments, context)) |> answer(spec)

      {:error, reason} ->
        {:error, "#{name}: #{reason}"}
    end
  end

  defp data!(_tool, {:ok, data}) when is_map(data) and not is_struct(data), do: {:ok, data}
  defp data!(tool, result), do: result!(tool, result)

  defp answer({:ok, data}, %ToolDecl{output_schema: nil}) when is_map(data), do: {:ok, data}

  defp answer({:ok, data}, %ToolDecl{name: name, output_schema: schema}) when is_map(data) do
    case Arguments.validate_output(schema, data) do
      {:ok, data} ->
        {:ok, data}

      {:error, reason} ->
        Logger.warning("#{name} returned data that does not match its output schema:\n#{reason}")
        {:error, "#{name}: returned data that does not match its output schema:\n#{reason}"}
    end
  end

  defp answer({tag, content}, _spec), do: {tag, joined(content)}

  defp joined(text) when is_binary(text), do: text
  defp joined(content), do: for(%Content.Text{text: text} <- content, into: "", do: text)

  @callers [:off, :on, :only]

  defguardp is_tool(tool)
            when is_atom(tool) or
                   (is_tuple(tool) and tuple_size(tool) == 2 and is_atom(elem(tool, 0)) and
                      is_list(elem(tool, 1)))

  @doc """
  Builds a session's tool list, partitioning tools by their `:codemode` option
  and validating all input and output schemas.

  Each tool in `tools` may include a `:codemode` option:

    * `:off` - exposed to the model only (default).
    * `:on` - exposed to both the model and codemode scripts.
    * `:only` - exposed to codemode scripts only.

  `build_list/2` strips `:codemode` from each tool's options, keeps `:off` and
  `:on` tools in the returned list, and—when any tool is `:on` or `:only`—appends
  `{Pea.Tool.Codemode, codemode_opts}` with `:shared` (`:on` tools) and
  `:exclusive` (`:only` tools) merged into `opts[:codemode]`.

      Pea.Tool.build_list(
        [{Pea.Tool.Read, codemode: :on}, {Pea.Tool.Write, codemode: :only}, Pea.Tool.Bash],
        codemode: [runtime: Pea.Codemode.QuickJS, timeout_ms: 5_000]
      )
      #=> {:ok,
      #=>  [Pea.Tool.Read, Pea.Tool.Bash,
      #=>   {Pea.Tool.Codemode,
      #=>    runtime: Pea.Codemode.QuickJS, timeout_ms: 5_000,
      #=>    shared: [Pea.Tool.Read], exclusive: [Pea.Tool.Write]}]}

  When no tool sets `codemode: :on` or `codemode: :only`, `Pea.Tool.Codemode` is
  not added:

      iex> Pea.Tool.build_list([Pea.Tool.Read, {Pea.Tool.Bash, codemode: :off}], [])
      {:ok, [Pea.Tool.Read, Pea.Tool.Bash]}

  ## Errors

  Returns `{:error, message}` when:

    * an entry in `tools` is not a module or `{module, keyword()}` tuple
    * two tools declare the same name
    * a tool sets `codemode: :on` or `:only` but `opts[:codemode]` is missing or not a keyword list
    * `Pea.Tool.Codemode` is passed directly in `tools`
    * `:codemode` on a tool is not `:off`, `:on`, or `:only`

  ```elixir
  iex> Pea.Tool.build_list([{Pea.Tool.Read, codemode: :on}], [])
  {:error, "read has codemode: :on, and there is no :codemode option"}

  iex> Pea.Tool.build_list([Pea.Tool.Read, {Pea.Tool.Read, max_bytes: 10}], [])
  {:error, ~s(two tools cannot claim one name: "read" by [Pea.Tool.Read, Pea.Tool.Read])}
  ```

  Raises `JSV.BuildError` if any tool's input or output schema is invalid.
  """
  @spec build_list([t()], keyword()) :: {:ok, [t()]} | {:error, String.t()}
  def build_list(tools, opts) when is_list(tools) and is_list(opts) do
    with {:ok, by_callers} <- pop_all_callers(tools),
         {:ok, tools} <- assemble(by_callers, opts),
         :ok <- unique_names(tools) do
      # Build schemas up front so invalid schemas fail at startup rather than on first call.
      tools |> Enum.flat_map(&schemas(spec(&1))) |> Enum.each(&Arguments.build!/1)

      {:ok, tools}
    end
  end

  defp schemas(%ToolDecl{input_schema: input, output_schema: output}),
    do: Enum.reject([input, output], &is_nil/1)

  defp unique_names(tools) do
    case tools
         |> Enum.group_by(&name/1, &module/1)
         |> Enum.filter(&match?({_, [_, _ | _]}, &1)) do
      [] ->
        :ok

      claimed ->
        claimed =
          Enum.map_join(claimed, "; ", fn {name, modules} ->
            "#{inspect(name)} by #{inspect(modules)}"
          end)

        {:error, "two tools cannot claim one name: #{claimed}"}
    end
  end

  defp assemble(by_callers, opts) do
    direct = for {callers, tool} <- by_callers, callers != :only, do: tool
    shared = for {:on, tool} <- by_callers, do: tool
    exclusive = for {:only, tool} <- by_callers, do: tool

    case Enum.find(by_callers, fn {callers, _tool} -> callers != :off end) do
      nil -> {:ok, direct}
      first -> with_codemode(direct, shared, exclusive, Keyword.fetch(opts, :codemode), first)
    end
  end

  defp with_codemode(direct, shared, exclusive, {:ok, codemode}, _first) when is_list(codemode) do
    codemode = Keyword.merge(codemode, shared: shared, exclusive: exclusive)
    {:ok, direct ++ [{Pea.Tool.Codemode, codemode}]}
  end

  defp with_codemode(_direct, _shared, _exclusive, {:ok, other}, _first),
    do: {:error, ":codemode takes the codemode tool's options, got: #{inspect(other)}"}

  defp with_codemode(_direct, _shared, _exclusive, :error, {callers, tool}),
    do:
      {:error,
       "#{name(tool)} has codemode: #{inspect(callers)}, and there is no :codemode option"}

  defp pop_all_callers(tools) do
    tools
    |> Enum.reduce_while({:ok, []}, fn tool, {:ok, acc} ->
      case pop_callers(tool) do
        {:ok, popped} -> {:cont, {:ok, [popped | acc]}}
        {:error, _text} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, by_callers} -> {:ok, Enum.reverse(by_callers)}
      error -> error
    end
  end

  defp pop_callers(tool) when is_tool(tool) do
    case module(tool) do
      Pea.Tool.Codemode ->
        {:error, "Pea.Tool.Codemode is added by build_list/2, not passed in its tools"}

      module ->
        pop_callers(tool, module, Keyword.pop(opts(tool), :codemode))
    end
  end

  defp pop_callers(other),
    do: {:error, "tools are modules or {module, options} pairs, got: #{inspect(other)}"}

  defp pop_callers(tool, _module, {nil, _opts}), do: {:ok, {:off, tool}}

  defp pop_callers(_tool, module, {callers, []}) when callers in @callers,
    do: {:ok, {callers, module}}

  defp pop_callers(_tool, module, {callers, opts}) when callers in @callers,
    do: {:ok, {callers, {module, opts}}}

  defp pop_callers(_tool, module, {other, _opts}),
    do: {:error, "#{inspect(module)} has codemode: #{inspect(other)}, not :off, :on or :only"}

  @doc """
  Returns the tool's declared name.

  ## Examples

      iex> Pea.Tool.name(Pea.Tool.Read)
      "read"

      iex> Pea.Tool.name({Pea.Tool.Read, max_bytes: 2000})
      "read"
  """
  @spec name(t()) :: String.t()
  def name(tool), do: spec(tool).name

  @doc """
  Returns the tool module from a module or `{module, opts}` tuple.

  ## Examples

      iex> Pea.Tool.module(Pea.Tool.Read)
      Pea.Tool.Read

      iex> Pea.Tool.module({Pea.Tool.Read, max_bytes: 2000})
      Pea.Tool.Read
  """
  @spec module(t()) :: module()
  def module({tool, opts}) when is_atom(tool) and is_list(opts), do: tool
  def module(tool) when is_atom(tool), do: tool

  @doc """
  Returns the tool's options list (`[]` for a bare module).

  ## Examples

      iex> Pea.Tool.opts({Pea.Tool.Read, max_bytes: 2000})
      [max_bytes: 2000]

      iex> Pea.Tool.opts(Pea.Tool.Read)
      []
  """
  @spec opts(t()) :: keyword()
  def opts({tool, opts}) when is_atom(tool) and is_list(opts), do: opts
  def opts(tool) when is_atom(tool), do: []

  @doc """
  Returns the `t:Pea.API.ToolDecl.t/0` for `tool`.

  ## Examples

      iex> Pea.Tool.spec(Pea.Tool.Read).name
      "read"

      iex> Pea.Tool.spec({Pea.Tool.Read, max_bytes: 2000}).name
      "read"
  """
  @spec spec(t()) :: ToolDecl.t()
  def spec(tool), do: module(tool).spec(opts(tool))

  @doc """
  Returns the `NimbleOptions` schema for `tool`.

  ## Examples

      iex> Keyword.keys(Pea.Tool.options(Pea.Tool.Read))
      [:max_bytes, :codemode_max_bytes, :max_range_file_bytes, :max_image_bytes]

      iex> Pea.Tool.options({Pea.Tool.Write, []})
      []
  """
  @spec options(t()) :: NimbleOptions.schema()
  def options(tool), do: module(tool).options()

  @doc """
  Formats a truncation footer note for showing `shown` of `total` bytes (`:first` or `:last`).

  ## Examples

      iex> Pea.Tool.truncation_note(4, 400)
      "\\n... showing the first 4 of 400 bytes ...\\n"

      iex> Pea.Tool.truncation_note(4, 400, :last)
      "\\n... showing the last 4 of 400 bytes ...\\n"
  """
  @spec truncation_note(non_neg_integer(), non_neg_integer(), :first | :last) :: String.t()
  def truncation_note(shown, total, kept \\ :first) when kept in [:first, :last] do
    "\n... showing the #{kept} #{shown} of #{total} bytes ...\n"
  end

  defp result!(_tool, {tag, content} = result)
       when tag in [:ok, :error] and (is_binary(content) or is_list(content)),
       do: result

  defp result!(tool, other) do
    raise ArgumentError,
          "#{inspect(tool)}.execute/2 returned #{inspect(other)}, which is neither " <>
            "{:ok, content} nor {:error, content}, where content is a binary or a list " <>
            "of content blocks."
  end

  defp tool_call_id!(%Context{tool_call_id: id}) when is_binary(id), do: id

  defp tool_call_id!(%Context{tool_call_id: other}) do
    raise ArgumentError,
          "Pea.Tool.Context needs a :tool_call_id to run a tool, got: #{inspect(other)}"
  end
end
