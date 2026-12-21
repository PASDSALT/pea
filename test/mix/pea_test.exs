defmodule Mix.PeaTest do
  @moduledoc """
  The bridge from a `--provider` argument to a module, shared by both mix tasks.

  Pea itself never turns a name into a module, so this is the one place a spelling
  rule lives, and the place a fifth provider's operator finds out how to name it.
  """

  use ExUnit.Case, async: true

  describe "provider!/1" do
    test "camelizes a bare name under Pea.API" do
      # No table: the module name is the persisted name camelized, which is what
      # makes `llama_cpp` reach `LlamaCpp` — and `acme` reach `Pea.API.Acme`
      # once the package that defines it is on the code path.
      assert Mix.Pea.provider!("local_messages") == Pea.API.LocalMessages
      assert Mix.Pea.provider!("llama_cpp") == Pea.API.LlamaCpp
    end

    test "takes a dotted name as the module itself" do
      # How a provider from outside this build is named — nothing here has to have
      # heard of it.
      assert Mix.Pea.provider!("Pea.API.LlamaCpp") == Pea.API.LlamaCpp
    end

    test "nil is a missing flag" do
      error = assert_raise Mix.Error, fn -> Mix.Pea.provider!(nil) end

      assert error.message =~ "--provider is required"
    end

    test "a name that is no module in this build says which module was looked for" do
      error = assert_raise Mix.Error, fn -> Mix.Pea.provider!("llamacpp") end

      assert error.message =~ "no module Pea.API.Llamacpp"

      error = assert_raise Mix.Error, fn -> Mix.Pea.provider!("Nope.Provider") end

      assert error.message =~ "no module Nope.Provider"
    end

    test "a module that is not a provider is refused before it is called" do
      # Otherwise the first callback on it is an UndefinedFunctionError from inside a
      # task, naming the callback rather than the mistake.
      error = assert_raise Mix.Error, fn -> Mix.Pea.provider!("Pea.Model") end

      assert error.message =~ "Pea.Model does not declare @behaviour Pea.API.Provider"
    end
  end
end
