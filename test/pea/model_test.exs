defmodule Pea.ModelTest do
  use ExUnit.Case, async: true

  alias Pea.API.Context
  alias Pea.API.Messages.Body
  alias Pea.{Message, Model}

  doctest Pea.Model

  describe "output_limit/1" do
    test "defaults to the modest ceiling" do
      assert Model.output_limit(model()) == 4096
      assert Model.output_limit(model()) == Model.default_output_limit()
    end

    test "a caller's request is honoured verbatim" do
      # No cap: the model has no ceiling to check against, and the service rejects an
      # ask above its own limit with a message naming the real one. A silent clamp
      # would answer a smaller question than the caller asked.
      assert Model.output_limit(model(max_tokens: 100)) == 100
      assert Model.output_limit(model(max_tokens: 64_000)) == 64_000
      assert Model.output_limit(model(max_tokens: 1_000_000)) == 1_000_000
    end

    # `opts[:max_tokens]` reads nil for a key that is absent and for a key given as
    # nil, and the two have to mean the same thing: a caller threading an unset
    # option through gets the default rather than a body with no `max_tokens` in it,
    # which the Messages API answers with a 400.
    test "an explicit nil means no opinion" do
      assert Model.output_limit(model(max_tokens: nil)) == Model.default_output_limit()
    end

    # Refused here rather than written into a request body the service rejects.
    test "a ceiling that is not a positive integer is refused" do
      for bad <- [0, -1, "100", 100.0] do
        assert_raise FunctionClauseError, fn -> Model.output_limit(model(max_tokens: bad)) end
      end
    end

    # A wire builder asks this function rather than reading `opts[:max_tokens]`
    # itself, so the default and the nil rule above hold on the wire too.
    test "the Messages wire builder asks this one question" do
      context = Context.new(messages: [Message.user("hi")])

      body = Body.build_body(context, model(max_tokens: 99))
      assert body["max_tokens"] == Model.output_limit(model(max_tokens: 99))

      body = Body.build_body(context, model(max_tokens: nil))
      assert body["max_tokens"] == Model.default_output_limit()
    end
  end

  # The alias the fixtures were recorded against, called with `opts`.
  defp model(opts \\ []), do: Model.new(Pea.API.LocalMessages, "pea-probe-2", opts)
end
