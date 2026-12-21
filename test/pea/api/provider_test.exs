defmodule Pea.API.ProviderTest do
  @moduledoc """
  The seam itself, checked over every provider that ships with Pea at once.

  What holds for *one* provider is `Pea.API.Provider.ConformanceTest`'s business,
  and each built-in's facade test runs that suite on itself. What is left here is
  what can only be said about the set: that the roster is the whole set in this
  build, that no two providers share a name, and that providers on one framing read
  each other's captures.

  `@built_ins` is hand-maintained, because a provider is a module a caller passes
  and there is no registry to read the list out of. `"is the whole set of providers
  in this build"` drives it from the other side: it walks the modules in `:pea`
  looking for the behaviour, so a fifth provider added and not listed fails here
  rather than going uncovered.
  """

  use ExUnit.Case, async: true

  alias Pea.API.Provider

  doctest Pea.API.Provider
  doctest Pea.API.Provider.ConformanceTest

  # The providers this build ships. Written out because nothing in Pea holds a
  # list of providers: a `t:Pea.Model.t/0` carries the module it was built by, so
  # routing needs no registry and a caller's own provider is passed the same way
  # these are. The drift test below is what keeps this list honest.
  @built_ins [Pea.API.LocalMessages, Pea.API.LlamaCpp]

  # Every required callback the behaviour declares, with its arity. Written out
  # rather than read from behaviour_info/1 so that removing a callback from the
  # behaviour and from every provider still leaves a failing test naming what went.
  @callbacks [
    name: 0,
    credentials: 1,
    request: 3,
    decoder: 1,
    translator: 1,
    request_id: 2,
    http_error: 3
  ]

  # The persisted-format bytes, pinned by hand. `c:Pea.API.Provider.name/0` is
  # written verbatim into every entry log an assistant message lands in, and read
  # back with no whitelist — so changing one of these strings changes what a
  # log written yesterday means. The fixtures under test/fixtures already hold
  # exactly these.
  @provenance %{
    Pea.API.LocalMessages => "local_messages",
    Pea.API.LlamaCpp => "llama_cpp"
  }

  # Every streaming capture in test/fixtures, paired with the provider it was taken
  # from. Driving this off the real files rather than hand-built bytes means a
  # capture added later is covered without anyone remembering to come back — the
  # "accounted for" test below is what makes forgetting impossible.
  @captures %{
    "llama_cpp_messages_haiku.sse" => Pea.API.LlamaCpp,
    "llama_cpp_messages_haiku_tools.sse" => Pea.API.LlamaCpp,
    "llama_cpp_messages_haiku_thinking.sse" => Pea.API.LlamaCpp
  }

  describe "name/0" do
    test "returns the string the entry log holds" do
      # A golden pin rather than a derivation. The conformance suite asks whether a
      # provider is self-consistent; this asks whether it still says what is already
      # written on disk, and the only way to ask that is to write the answer out.
      for {module, name} <- @provenance do
        assert module.name() == name
      end
    end

    test "no two providers share a name" do
      # Two providers under one name make a log line ambiguous about which module
      # wrote it, which is the whole thing a name is for.
      names = for module <- @built_ins, do: module.name()

      assert names == Enum.uniq(names)
    end
  end

  describe "@built_ins" do
    test "is the whole set of providers in this build" do
      # The drift test that lets every loop in this file be a list literal. Asserted
      # by walking the modules `:pea` compiled and asking which declare the behaviour.
      #
      # `Application.spec/2` rather than a wildcard over lib/: it reads the modules
      # actually in the build, which is what a caller of a provider would find.
      declared =
        :pea
        |> Application.spec(:modules)
        |> Enum.filter(fn module ->
          Code.ensure_loaded?(module) and
            Provider in (module.module_info(:attributes)[:behaviour] || [])
        end)
        |> Enum.sort()

      assert declared == Enum.sort(@built_ins)
    end

    test "is the set the provenance table pins" do
      assert Enum.sort(Map.keys(@provenance)) == Enum.sort(@built_ins)
    end

    test "covers every capture owner and has captures for every decoder" do
      owners = @captures |> Map.values() |> Enum.uniq() |> Enum.sort()

      assert owners -- @built_ins == []
      assert MapSet.new(owners, &decoder_module/1) == MapSet.new(@built_ins, &decoder_module/1)
    end
  end

  describe "the behaviour's callbacks" do
    test "are the ones written down here, and none is optional" do
      # The hand list guards the direction behaviour_info/1 cannot: a callback removed
      # from the behaviour and from every provider at once.
      required =
        Provider.behaviour_info(:callbacks) -- Provider.behaviour_info(:optional_callbacks)

      assert Enum.sort(required) == Enum.sort(@callbacks)

      assert Provider.behaviour_info(:optional_callbacks) == []
    end
  end

  describe "captures" do
    test "every fixture in the directory is accounted for above" do
      # Otherwise the loops silently stop covering a capture the moment one is added,
      # which is the failure mode that let --decode break twice.
      streaming =
        "test/fixtures/*.{bin,sse}"
        |> Path.wildcard()
        |> Enum.map(&Path.basename/1)
        |> Enum.sort()

      assert streaming == @captures |> Map.keys() |> Enum.sort()
    end

    test "every provider on a framing decodes every capture of that framing" do
      # Which providers share a framing is read off the modules rather than written
      # down: two providers whose `decoder/1` names the same module speak the same
      # wire, and each has to read what the other's service sent. If two providers on
      # one framing ever stop decoding each other's bytes, a tolerance one service
      # needs has been put in the wrong place, and this is where that shows up.
      for {name, owner} <- @captures do
        bytes = File.read!("test/fixtures/#{name}")
        framing = decoder_module(owner)

        for module <- @built_ins, decoder_module(module) == framing do
          model = Pea.Model.new(module, "pea-conformance-#{module.name()}")
          {^framing, decoder} = module.decoder(model)

          assert {:ok, [_ | _], _decoder} = framing.decode(decoder, bytes),
                 "#{name} did not decode under #{inspect(module)}'s #{inspect(framing)}"
        end
      end
    end
  end

  defp decoder_module(provider) do
    model = Pea.Model.new(provider, "pea-conformance-#{provider.name()}")
    {module, _state} = provider.decoder(model)
    module
  end
end
