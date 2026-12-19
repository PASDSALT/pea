defmodule Pea.Tool.ContextTest do
  use ExUnit.Case, async: true

  alias Pea.Tool.Context

  doctest Pea.Tool.Context

  describe "new/1" do
    test "defaults root to the current working directory" do
      assert Context.new().root == File.cwd!()
    end

    # Expansion is not tidiness: resolve/2 appends a separator to the root and tests
    # a prefix, so "/app/" and "/app" would be different roots for the same
    # directory, and one of them would refuse every path under it.
    test "expands root, so it has no trailing separator, `.` or `..`" do
      assert Context.new(root: "/app/").root == "/app"
      assert Context.new(root: "/app/lib/../test").root == "/app/test"
      assert Context.new(root: "/app/./lib").root == "/app/lib"
    end

    test "carries the session and tool call ids, and per-tool opts" do
      context =
        Context.new(
          root: "/app",
          session_id: "s1",
          tool_call_id: "call_1",
          opts: [max_bytes: 10]
        )

      assert context.session_id == "s1"
      assert context.tool_call_id == "call_1"
      assert context.opts == [max_bytes: 10]
    end

    test "ids and opts are optional" do
      context = Context.new(root: "/app")

      assert context.session_id == nil
      assert context.tool_call_id == nil
      assert context.opts == []
    end

    # struct!/2 is what buys this, and it is the reason the context is a struct
    # rather than a keyword list: a misspelled option in a keyword list is a
    # default silently taking effect.
    test "an unknown key is a failure, not a silent default" do
      assert_raise KeyError, fn -> Context.new(rooot: "/app") end
    end
  end

  describe "opt/3" do
    test "reads a per-tool option, or the default" do
      context = Context.new(root: "/app", opts: [max_bytes: 10, timeout: 500])

      assert Context.opt(context, :max_bytes, 4096) == 10
      assert Context.opt(context, :timeout, 5_000) == 500
      assert Context.opt(context, :missing, :fallback) == :fallback
    end

    test "nil is a value a caller can set, distinct from absent" do
      context = Context.new(root: "/app", opts: [max_bytes: nil])

      assert Context.opt(context, :max_bytes, 4096) == nil
    end
  end
end
