defmodule Pea.ToolTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Pea.API.ToolDecl
  alias Pea.Content
  alias Pea.Message
  alias Pea.Test.Tools
  alias Pea.Tool
  alias Pea.Tool.Bash
  alias Pea.Tool.Context
  alias Pea.Tool.Read

  doctest Pea.Tool

  setup do
    {:ok, context: Context.new(root: "/app", session_id: "s1", tool_call_id: "call_1")}
  end

  describe "run/3" do
    test "returns a tool result naming the call and the tool", %{context: context} do
      result = Tool.run(Tools.Echo, %{"text" => "hello"}, context)

      assert %Message.ToolResult{} = result
      assert result.tool_call_id == "call_1"
      assert result.tool_name == "echo"
      assert Message.text(result) == "hello"
      refute result.error?
    end

    # A tool run is an event that just happened, so the constructor's default of
    # DateTime.utc_now/0 is the right one here — unlike Pea.Session.Entry.message/1,
    # which passes `timestamp: nil` because a message derived from a stored entry has
    # no moment of its own.
    test "stamps the moment the tool ran", %{context: context} do
      result = Tool.run(Tools.Echo, %{"text" => "hello"}, context)

      assert %DateTime{} = result.timestamp
    end

    test "a failure is content plus error?, not an exception", %{context: context} do
      result = Tool.run(Tools.Failing, %{}, context)

      assert result.error?
      assert Message.text(result) =~ "failing failed:"
      assert Message.text(result) =~ "nothing to be done"
    end

    # The one field of the result that is not the tool's to decide. An execute/2
    # returning content and a boolean would let a tool report a failure as a success,
    # and the flag is what the model reads as "this did not work".
    test "error? is the tag, whatever the content says", %{context: context} do
      assert Tool.run(Tools.Echo, %{"text" => "failed"}, context).error? == false
      assert Tool.run(Tools.Failing, %{}, context).error? == true
    end

    test "run/3 does not rescue: a raising tool raises", %{context: context} do
      assert_raise RuntimeError, "tool blew up", fn ->
        Tool.run(Tools.Crashing, %{}, context)
      end
    end

    # Raised rather than reported: see the module note on `error?` for why neither
    # answer would be honest. The effect has happened by the time the shape is seen,
    # which is why the message names the tool and the callback: "it ran and then the
    # shape was wrong" is the bug report a tool author needs.
    test "an execute/2 returning an unrecognised shape raises, naming the tool",
         %{context: context} do
      for shape <- ["bare_error", "three_tuple"] do
        assert_raise ArgumentError,
                     ~r/Pea\.Test\.Tools\.BadShape\.execute\/2 returned/,
                     fn -> Tool.run(Tools.BadShape, %{"shape" => shape}, context) end

        assert_received {:executed, _}
      end
    end

    # Pea.Session.Entry's id! guard, one layer up and for the same reason: nil
    # satisfies @enforce_keys, so a result with no tool_call_id would be built
    # happily here and rejected by the provider several layers later.
    test "a context with no tool_call_id is refused, by name" do
      context = Context.new(root: "/app")

      assert_raise ArgumentError, ~r/needs a :tool_call_id/, fn ->
        Tool.run(Tools.Echo, %{"text" => "hi"}, context)
      end
    end
  end

  describe "what execute/2 returns" do
    test "a binary becomes a single text block", %{context: context} do
      assert Tool.run(Tools.Echo, %{"text" => "a string"}, context).content == [
               Content.text("a string")
             ]
    end

    test "content blocks pass through", %{context: context} do
      assert Tool.run(Tools.Blocks, %{}, context).content == [Content.text("in a block")]
    end

    # Loud rather than inspected: a struct dump reaching a model reads as though the
    # tool worked, and costs tokens saying nothing. Pea.Message.tool_result/4 would
    # refuse this too, but with a FunctionClauseError naming Pea.Message — the layer
    # that noticed rather than the module that has to change.
    test "content a result cannot carry raises, naming the tool", %{context: context} do
      assert_raise ArgumentError, ~r/Pea\.Test\.Tools\.Unrenderable\.execute\/2 returned/, fn ->
        Tool.run(Tools.Unrenderable, %{}, context)
      end
    end
  end

  describe "build_list/2" do
    alias Pea.Tool.{Bash, Codemode, Read, Write}

    @codemode [runtime: SomeRuntime, timeout_ms: 5_000]

    test "keeps :off and :on tools and appends a codemode tool" do
      tools = [{Read, codemode: :on}, {Write, codemode: :only}, Bash]

      assert Pea.Tool.build_list(tools, codemode: @codemode) ==
               {:ok,
                [
                  Read,
                  Bash,
                  {Codemode,
                   runtime: SomeRuntime, timeout_ms: 5_000, shared: [Read], exclusive: [Write]}
                ]}
    end

    test "strips :codemode and keeps the other options" do
      tools = [{Read, codemode: :on, max_bytes: 10}, {Bash, codemode: :off, timeout: 1}]

      assert {:ok, [{Read, max_bytes: 10}, {Bash, timeout: 1}, {Codemode, opts}]} =
               Pea.Tool.build_list(tools, codemode: @codemode)

      assert opts[:shared] == [{Read, max_bytes: 10}]
      assert opts[:exclusive] == []
    end

    test "keeps tools without :codemode as given" do
      tools = [Read, {Bash, []}, {Write, max_bytes: 1}]
      assert Pea.Tool.build_list(tools, codemode: @codemode) == {:ok, tools}
    end

    test "adds no codemode tool for a list with only :off tools" do
      assert Pea.Tool.build_list([{Read, codemode: :off}], codemode: @codemode) ==
               {:ok, [Read]}
    end

    test "returns an error for :on or :only without a :codemode option" do
      assert Pea.Tool.build_list([Bash, {Write, codemode: :only}], []) ==
               {:error, "write has codemode: :only, and there is no :codemode option"}
    end

    test "returns an error for a codemode tool in the list" do
      for tool <- [Codemode, {Codemode, runtime: SomeRuntime}] do
        assert Pea.Tool.build_list([tool], codemode: @codemode) ==
                 {:error, "Pea.Tool.Codemode is added by build_list/2, not passed in its tools"}
      end
    end

    test "returns an error for an unknown mode" do
      assert Pea.Tool.build_list([{Read, codemode: true}], codemode: @codemode) ==
               {:error, "Pea.Tool.Read has codemode: true, not :off, :on or :only"}
    end

    test "returns an error for :codemode options that aren't a keyword list" do
      assert Pea.Tool.build_list([{Read, codemode: :on}], codemode: SomeRuntime) ==
               {:error, ":codemode takes the codemode tool's options, got: SomeRuntime"}
    end

    test "returns an error for a term that is not a tool" do
      declaration = ToolDecl.new("read", "Read a file", %{"type" => "object"})

      for other <- [declaration, {declaration, []}, {Read}, {Read, "not a keyword list"}] do
        assert {:error, "tools are modules or {module, options} pairs, got: " <> got} =
                 Pea.Tool.build_list([Bash, other], [])

        assert got == inspect(other)
      end
    end

    test "returns an error for two tools with one name, naming both modules" do
      assert Pea.Tool.build_list([Tools.Echo, Bash, Tools.EchoTwice], []) ==
               {:error,
                ~s(two tools cannot claim one name: "echo" by [Pea.Test.Tools.Echo, Pea.Test.Tools.EchoTwice])}

      assert {:error, "two tools cannot claim one name: " <> _} =
               Pea.Tool.build_list([{Tools.EchoTwice, a: 1}, Tools.Echo], [])
    end

    test "raises for a tool whose input or output schema cannot be built" do
      for tool <- [Tools.BadSchema, Tools.BadOutputSchema] do
        assert_raise JSV.BuildError, fn -> Pea.Tool.build_list([Tools.Echo, tool], []) end
      end
    end
  end

  describe "name/1" do
    test "reads the name off the tool's own spec" do
      assert Tool.name(Tools.Echo) == Tools.Echo.spec([]).name
      assert Tool.name(Read) == "read"
    end

    test "a configured tool has the same name as the module in it" do
      assert Tool.name({Read, max_bytes: 10}) == "read"
    end
  end

  # The four accessors that let every consumer take a `t()` without writing the
  # unwrapping itself — which is the whole reason the union is safe to pass around.
  describe "module/1 and opts/1" do
    test "a bare module is a tool with no options" do
      assert Tool.module(Tools.Echo) == Tools.Echo
      assert Tool.opts(Tools.Echo) == []
    end

    test "a configured tool carries both" do
      assert Tool.module({Tools.Echo, limit: 10}) == Tools.Echo
      assert Tool.opts({Tools.Echo, limit: 10}) == [limit: 10]
    end

    # An empty list is the pair form spelled out, not a shape to reject: a host building
    # its list with `{tool, Keyword.take(config, [...])}` produces it whenever the
    # config had nothing for that tool.
    test "a configured tool with no options is the bare form" do
      assert Tool.module({Tools.Echo, []}) == Tools.Echo
      assert Tool.opts({Tools.Echo, []}) == []
    end
  end

  describe "spec/1" do
    test "takes either shape and returns the module's own declaration" do
      assert Tool.spec(Read) == Read.spec([])
      assert Tool.spec({Read, max_bytes: 10}) == Read.spec([])
    end

    # What a host maps over its own `:tools` to build a `Pea.API.Context` by hand, and
    # the reason it exists: `& &1.spec([])` works on a module and raises on a pair.
    test "maps over a mixed list" do
      tools = [Read, {Bash, timeout: 600_000}]

      assert Enum.map(tools, &Tool.spec/1) == [Read.spec([]), Bash.spec(timeout: 600_000)]
    end

    test "hands the tool its options" do
      assert Tool.spec({Tools.Configured, limit: 3}).description == "Reports its :limit, 3"
      assert Tool.spec(Tools.Configured).description == "Reports its :limit, default"
    end
  end

  describe "options/1" do
    test "takes either shape and returns the module's own schema" do
      assert Tool.options(Read) == Read.options()
      assert Tool.options({Read, max_bytes: 10}) == Read.options()

      assert Keyword.keys(Read.options()) == [
               :max_bytes,
               :codemode_max_bytes,
               :max_range_file_bytes,
               :max_image_bytes
             ]
    end
  end

  describe "run/3 checks arguments against the input schema" do
    defmodule Measure do
      @behaviour Pea.Tool

      @impl Pea.Tool
      def spec(_opts) do
        ToolDecl.new("measure", "Takes one of each type", %{
          "type" => "object",
          "properties" => %{
            "label" => %{"type" => "string", "minLength" => 1},
            "count" => %{"type" => "integer", "minimum" => 1},
            "ratio" => %{"type" => "number"},
            "mode" => %{"enum" => ["fast", "slow"]},
            "flag" => %{"type" => "boolean"}
          },
          "required" => ["label"]
        })
      end

      @impl Pea.Tool
      def execution_mode, do: :parallel

      @impl Pea.Tool
      def options, do: []

      @impl Pea.Tool
      def execute(arguments, context) do
        send(Keyword.fetch!(context.opts, :test), {:executed, arguments})
        {:ok, "measured"}
      end
    end

    setup %{context: context} do
      {:ok, context: %{context | opts: [test: self()]}}
    end

    test "arguments that match reach execute/2", %{context: context} do
      arguments = %{"label" => "a", "count" => 3, "ratio" => 0.5, "mode" => "fast"}

      result = Tool.run(Measure, arguments, context)

      assert Message.text(result) == "measured"
      refute result.error?
      assert_received {:executed, ^arguments}
    end

    test "arguments that do not match are an error result, and execute/2 never runs",
         %{context: context} do
      arguments = %{"count" => 0, "ratio" => "half", "mode" => "medium", "flag" => "yes"}

      result = Tool.run(Measure, arguments, context)

      assert result.error?
      assert result.tool_name == "measure"

      assert Message.text(result) ==
               """
               measure: invalid arguments:
               "count": value 0 is lower than minimum 1
               "flag": value is not of type boolean
               "mode": value must be one of the enum values: "fast" or "slow"
               "ratio": value is not of type number
               property 'label' is required\
               """

      refute_received {:executed, _}
    end

    test "an empty string fails minLength", %{context: context} do
      result = Tool.run(Measure, %{"label" => ""}, context)

      assert Message.text(result) ==
               ~s(measure: invalid arguments:\n"label": value length must be at least 1 but is 0)
    end

    test "a null argument counts as not given", %{context: context} do
      result = Tool.run(Measure, %{"label" => "a", "count" => nil}, context)

      refute result.error?
      assert_received {:executed, %{"label" => "a"} = arguments}
      refute is_map_key(arguments, "count")
    end

    test "execute/2 gets the arguments as the schema casts them", %{context: context} do
      Tool.run(Measure, %{"label" => "a", "count" => 5.0}, context)

      assert_received {:executed, %{"count" => 5}}
    end
  end

  describe "call/3" do
    test "returns the data a tool gives a script", %{context: context} do
      assert Tool.call(Tools.Counting, %{"lines" => 3}, context) == {:ok, %{"lines" => 3}}
    end

    test "run/3 still gets the model's text", %{context: context} do
      assert Message.text(Tool.run(Tools.Counting, %{"lines" => 3}, context)) == "3 lines"
    end

    test "data that breaks the tool's output schema is an error and a warning",
         %{context: context} do
      log =
        capture_log(fn ->
          assert {:error, text} = Tool.call(Tools.Counting, %{"lines" => "three"}, context)
          assert text =~ "counting: returned data that does not match its output schema:"
          assert text =~ ~s("lines")
        end)

      assert log =~ "counting returned data that does not match its output schema"
    end

    test "data from a tool with no output schema is not checked", %{context: context} do
      assert {:ok, %{"text" => "hi"}} =
               Tool.call(Tools.Data, %{"data" => %{"text" => "hi"}}, context)
    end

    test "content is joined into one string, and images are dropped", %{context: context} do
      arguments = %{"text" => "ab", "times" => 2, "image" => true}

      assert Tool.call(Tools.Large, arguments, context) == {:ok, "abab!"}
    end

    test "an error is the tool's text", %{context: context} do
      assert Tool.call(Tools.Failing, %{}, context) ==
               {:error, "failing failed: nothing to be done"}
    end

    test "arguments that don't match are an error naming the tool", %{context: context} do
      assert {:error, "counting: invalid arguments:\n" <> _} =
               Tool.call(Tools.Counting, %{}, context)
    end

    test "a map is data only for a script", %{context: context} do
      assert_raise ArgumentError, ~r/Data\.execute\/2 returned/, fn ->
        Tool.run(Tools.Data, %{"data" => %{"text" => "hi"}}, context)
      end
    end

    test "a context with no tool_call_id is refused" do
      assert_raise ArgumentError, ~r/needs a :tool_call_id/, fn ->
        Tool.call(Tools.Counting, %{"lines" => 3}, Context.new())
      end
    end
  end
end
