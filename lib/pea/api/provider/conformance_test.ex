defmodule Pea.API.Provider.ConformanceTest do
  @moduledoc """
  Asserts the `Pea.API.Provider` contract against one provider, as an ExUnit suite.

      defmodule Pea.API.AcmeTest do
        use ExUnit.Case, async: true

        use Pea.API.Provider.ConformanceTest,
          provider: Pea.API.Acme,
          captures: ["test/fixtures/acme_haiku.sse", "test/fixtures/acme_haiku_tools.sse"],
          errors: Pea.API.Acme.Errors
      end

  ## Options

    * `:provider` - required. The module under test.
    * `:captures` - paths to captured streaming responses. Each replays byte by byte
      to a message with a stop reason. Defaults to `[]`. `mix pea.capture` writes
      them.
    * `:credentials` - a one-argument function from a secret to model options that
      make `c:Pea.API.Provider.credentials/1` carry it. Defaults to a `:credentials`
      option holding `%provider.Credentials{token: secret}`.
    * `:credentials_required` - whether `c:Pea.API.Provider.credentials/1` errors
      on a model with no credentials and none configured. Defaults to `true`.
    * `:errors` - the provider's `Pea.API.Errors` module. Optional. Adds the error
      vocabulary tests.

  ## Tests

    * The behaviour is declared and every required callback is exported. `name/0`
      is a string. `Pea.Model.new/3` accepts any non-empty id. The named decoder and
      translator implement their behaviours. `request/3` returns a URL, header
      pairs, and a JSON object body.
    * `credentials/1` agrees with `:credentials_required` on a model with no
      `:credentials` and none configured. A supplied struct is picked
      up. The secret appears in no `inspect/1` output. Another provider's
      credentials struct is a `:missing_credentials` error.
    * Decoder and translator states are structs. An empty binary decodes to no
      events. A fresh message is `:pending` and attributed. `put_request_id/2`
      lands on the message. `finish/2` on nothing is a `:protocol` error and a
      forced error wins. `http_error/3` carries status and
      `detail.body_bytes`.
    * Every capture exists and replays to `:message_end`.
    * With `:errors`, an unknown string and `nil` parse to `nil`. `http_error/3`
      on a 400 with an unknown code is `:http` and keeps the code in
      `provider_code`.
  """

  alias Pea.API.{Context, Decoder, Event, Provider, Translator}
  alias Pea.API.Provider.ConformanceTest.ForeignCredentials
  alias Pea.{Message, Model}

  defmodule ForeignCredentials do
    @moduledoc false
    defstruct [:token]
  end

  @doc false
  defmacro __using__(opts) do
    # A missing :provider raises at compile time, naming what to pass. A nil reaching
    # the tests would fail each one with an UndefinedFunctionError on nil, which
    # describes the symptom instead of the mistake.
    provider =
      case Keyword.fetch(opts, :provider) do
        {:ok, module} ->
          module

        :error ->
          raise ArgumentError,
                "use Pea.API.Provider.ConformanceTest expects :provider, the module " <>
                  "implementing Pea.API.Provider — e.g. provider: Pea.API.Acme"
      end

    captures = Keyword.get(opts, :captures, [])

    credentials =
      Keyword.get(
        opts,
        :credentials,
        quote do
          fn secret ->
            [credentials: struct!(Module.concat(unquote(provider), Credentials), token: secret)]
          end
        end
      )

    errors = Keyword.get(opts, :errors)
    credentials_required = Keyword.get(opts, :credentials_required, true)

    quote do
      @conformance_provider unquote(provider)
      @conformance_captures unquote(captures)
      @conformance_credentials_required unquote(credentials_required)

      # The consumer's function rather than a module attribute, because a function
      # cannot be escaped into one. Named so nothing in the consumer collides with it.
      defp __conformance_credentials__(secret), do: unquote(credentials).(secret)

      unquote(seam_tests())
      unquote(credentials_tests())
      unquote(wire_tests())
      unquote(capture_tests())
      unquote(if errors, do: errors_tests(errors))
    end
  end

  # Generated in helpers rather than inline, so the quoted body stays readable and
  # each block can be reasoned about on its own.
  # The provider and `:credentials_required` reach each test through its context
  # rather than as module attributes: a literal lets the compiler warn that a branch
  # on it is constant, which for a suite that runs on either answer is exactly the
  # wrong reading.
  defp seam_tests do
    quote do
      describe "conformance: the behaviour" do
        setup do
          %{provider: @conformance_provider}
        end

        test "declares @behaviour Pea.API.Provider", %{provider: provider} do
          Code.ensure_loaded!(provider)

          assert unquote(Provider) in (provider.module_info(:attributes)[:behaviour] || []),
                 "#{inspect(provider)} does not declare @behaviour Pea.API.Provider"
        end

        test "exports every required callback at the declared arity", %{provider: provider} do
          # ensure_loaded! first: function_exported?/3 answers false for a module that
          # has been compiled but not yet loaded.
          Code.ensure_loaded!(provider)

          for {name, arity} <- unquote(__MODULE__).required_callbacks() do
            assert function_exported?(provider, name, arity),
                   "#{inspect(provider)} is missing #{name}/#{arity}"
          end
        end

        test "name/0 is a string", %{provider: provider} do
          assert is_binary(provider.name()),
                 "#{inspect(provider)} gave a non-string name"
        end

        test "an empty model id is refused", %{provider: provider} do
          assert_raise FunctionClauseError, fn -> Model.new(provider, "") end
        end

        test "a model carries the provider it was built on", %{provider: provider} do
          assert %unquote(Model){} = model = Model.new(provider, "pea-conformance")

          assert model.provider == provider
        end

        test "a model is built for an id nobody has heard of", %{provider: provider} do
          # The service that serves a model is the thing that knows what it serves,
          # and a local list can only be out of date in the direction that refuses
          # working requests.
          id = "pea-unheard-of-#{provider.name()}"

          assert Model.new(provider, id).id == id
        end

        test "the decoder and translator it names implement their behaviours", %{
          provider: provider
        } do
          # `decoder/1` returning `{module, state}` makes the dispatch dynamic, so the
          # link from a provider to the module it names is asserted here rather than
          # by the compiler. Both halves: the declaration, and every callback exported.
          model = unquote(__MODULE__).conformance_model(provider)

          for {callback, behaviour} <- [
                decoder: unquote(Decoder),
                translator: unquote(Translator)
              ] do
            {collaborator, _state} = apply(provider, callback, [model])

            unquote(__MODULE__).assert_implements!(
              collaborator,
              behaviour,
              "#{inspect(provider)}.#{callback}/1"
            )
          end
        end

        test "request/3 returns a URL, header pairs and an encoded JSON body", %{
          provider: provider
        } do
          model =
            unquote(__MODULE__).conformance_model(
              provider,
              __conformance_credentials__("sk-request")
            )

          context = unquote(__MODULE__).conformance_context()
          {:ok, credentials} = provider.credentials(model)

          assert %{url: url, headers: headers, body: body} =
                   provider.request(context, model, credentials)

          assert is_binary(url) and String.starts_with?(url, "http")

          assert Enum.all?(
                   headers,
                   &match?({name, value} when is_binary(name) and is_binary(value), &1)
                 )

          assert {:ok, %{}} = JSON.decode(body)
        end
      end
    end
  end

  defp credentials_tests do
    quote do
      describe "conformance: credentials/1" do
        setup do
          %{provider: @conformance_provider, required?: @conformance_credentials_required}
        end

        test "no credentials errors, or succeeds, according to :credentials_required", %{
          provider: provider,
          required?: required?
        } do
          # For a provider that needs a key, an absent one is a return value from
          # Pea.API.stream/2 rather than a terminal event on a stream that never sent
          # anything. For one that does not, no credentials is the ordinary case.
          unquote(__MODULE__).assert_unconfigured!(provider)
          model = unquote(__MODULE__).conformance_model(provider)

          if required? do
            assert {:error, error} = provider.credentials(model)

            assert error.type == :missing_credentials,
                   "#{inspect(provider)} gave #{inspect(error.type)}"

            # And the message says what to set, because the whole point of failing
            # here is to tell the caller.
            assert error.message != ""
          else
            assert {:ok, _credentials} = provider.credentials(model)
          end
        end

        test "optional credentials still pick up a struct that is supplied", %{
          provider: provider,
          required?: required?
        } do
          # What keeps "optional" from degrading into "ignored": an unauthenticated
          # request to a server started with --api-key is a 401 that names nothing.
          if not required? do
            model =
              unquote(__MODULE__).conformance_model(
                provider,
                __conformance_credentials__("sk-present")
              )

            assert {:ok, credentials} = provider.credentials(model)

            assert "sk-present" in Map.values(Map.from_struct(credentials)),
                   "#{inspect(provider)} dropped an explicitly supplied key"
          end
        end

        test "the credential is unreachable through inspect/1", %{provider: provider} do
          # The leak this closes is the VM's: process arguments are formatted into
          # crash reports, so a struct with the default Inspect puts the key in a log
          # without any code logging anything.
          canary = "sk-leak-canary"

          model =
            unquote(__MODULE__).conformance_model(provider, __conformance_credentials__(canary))

          assert {:ok, credentials} = provider.credentials(model),
                 "credentials/1 did not resolve from the model options the :credentials " <>
                   "function built; pass credentials: fn secret -> opts end"

          # The structural half: a struct with neither a @derive nor a defimpl falls
          # through to Inspect.Any, which prints every field.
          refute Inspect.impl_for(credentials) == Inspect.Any,
                 "#{inspect(provider)}'s credentials struct has no Inspect derive"

          # And the canary, which catches a hand-written impl or a derive whose
          # `only:` list names the token.
          rendered = inspect(credentials, limit: :infinity)

          refute rendered =~ canary,
                 "#{inspect(provider)} renders its credential: #{rendered}"
        end

        test "another provider's credentials struct is an error, not a crash", %{
          provider: provider
        } do
          # credentials/1 runs in the caller's process, which is what makes a
          # CaseClauseError worse than a crash: its report prints the offending
          # struct, and so the key, into the caller's log.
          wrong = %unquote(ForeignCredentials){
            token: "sk-wrong-provider"
          }

          model = unquote(__MODULE__).conformance_model(provider, credentials: wrong)

          assert {:error, error} = provider.credentials(model)

          assert error.type == :missing_credentials,
                 "#{inspect(provider)} gave #{inspect(error.type)}"

          refute error.message =~ "sk-wrong-provider"
          refute inspect(error) =~ "sk-wrong-provider"
        end

        test "a required credential that is absent leaves no secret in the error", %{
          provider: provider,
          required?: required?
        } do
          # Gated on :credentials_required because the claim is about the error path.
          if required? do
            unquote(__MODULE__).assert_unconfigured!(provider)
            model = unquote(__MODULE__).conformance_model(provider)
            {:error, error} = provider.credentials(model)
            refute inspect(error) =~ "secret"
          end
        end
      end
    end
  end

  defp wire_tests do
    quote do
      describe "conformance: decoder, translator and errors" do
        setup do
          provider = @conformance_provider
          model = unquote(__MODULE__).conformance_model(provider)
          {decoder_module, decoder} = provider.decoder(model)
          {translator_module, translator} = provider.translator(model)

          %{
            provider: provider,
            model: model,
            decoder_module: decoder_module,
            decoder: decoder,
            translator_module: translator_module,
            translator: translator
          }
        end

        test "the decoder and translator states are structs", context do
          # Structs, not processes: Pea.API.Request owns both and threads them, which
          # is what makes a crash in the HTTP child cost the connection and nothing
          # else.
          assert is_struct(context.decoder)
          assert is_struct(context.translator)
        end

        test "an empty byte string decodes to no events without failing", context do
          assert {:ok, [], _decoder} = context.decoder_module.decode(context.decoder, <<>>)
        end

        test "a fresh translator's message is pending and attributed", context do
          message = context.translator_module.message(context.translator)

          assert message.stop_reason == :pending
          assert message.model == context.model.id

          # As the name the log persists rather than the module the request was
          # routed through.
          assert message.provider == context.provider.name()
        end

        test "put_request_id/2 lands on the message as request_id", context do
          message =
            context.translator
            |> context.translator_module.put_request_id("req-123")
            |> context.translator_module.message()

          assert message.request_id == "req-123"
        end

        test "put_request_id/2 accepts nil, since a header may be absent", context do
          message =
            context.translator
            |> context.translator_module.put_request_id(nil)
            |> context.translator_module.message()

          assert message.request_id == nil
        end

        test "request_id/2 returns nil rather than raising on headers it does not find",
             context do
          model = Model.new(context.provider, "pea-conformance")

          assert context.provider.request_id(model, []) == nil

          assert context.provider.request_id(model, [{"content-type", "application/json"}]) ==
                   nil
        end

        test "finish/2 on a stream with nothing in it is an error, never a done", context do
          # A response that produced no frames has not stopped for any reason the
          # protocol described, and :message_end would hand a caller an empty message
          # that looks like the model's answer.
          assert {:error, :error, _partial, error} =
                   context.translator_module.finish(context.translator, nil)

          # :protocol rather than the provider's own vocabulary — a response that
          # carried no frames is a failure of the wire.
          assert error.type == :protocol
        end

        test "finish/2 with a forced error wins over whatever the protocol said", context do
          forced = Pea.Error.new(:aborted, message: "cancelled")

          assert {:error, :aborted, partial, error} =
                   context.translator_module.finish(context.translator, forced)

          assert error.message == "cancelled"

          # The partial comes back on the error rather than discarded: a cancelled
          # generation produced tokens that were billed for.
          assert partial.stop_reason == :aborted
        end

        test "http_error/3 carries the status through", context do
          error = context.provider.http_error(429, [], "")

          assert error.type == :rate_limited
          assert error.status == 429

          # A message even with an empty body, because "HTTP 429" in a log beats nil.
          assert error.message != nil
          assert error.detail.body_bytes == 0
        end

        test "http_error/3 does not raise on a body that is not JSON at all", context do
          assert %Pea.Error{type: :server_error} =
                   context.provider.http_error(502, [], "<html>gateway</html>")
        end

        test "http_error/3 records the byte size of the body it was given", context do
          # Pea.API.Request caps the body it accumulates, so the size is the only way
          # a reader can tell a truncated error body from a short one.
          body = ~s({"error":{"type":"overloaded_error","message":"overloaded"}})
          error = context.provider.http_error(529, [], body)

          assert error.detail.body_bytes == byte_size(body)
        end
      end
    end
  end

  defp capture_tests do
    quote do
      describe "conformance: captured responses" do
        setup do
          %{provider: @conformance_provider}
        end

        test "each capture replays, byte by byte, to a message with a stop reason", %{
          provider: provider
        } do
          model = unquote(__MODULE__).conformance_model(provider)

          for path <- @conformance_captures do
            {events, message} = unquote(__MODULE__).replay(model, path)

            assert {:message_end, _reason, ^message} = List.last(events),
                   "#{path} did not replay to :message_end: #{inspect(List.last(events))}"

            assert message.stop_reason != :pending, "#{path} replayed to a pending message"
            assert message.provider == provider.name()
          end
        end

        test "every capture named exists" do
          for path <- @conformance_captures do
            assert File.exists?(path), "#{path} is not a file"
          end
        end
      end
    end
  end

  # Generated only when `:errors` was given: a test over no module would pass by
  # doing nothing, and a passing test that asserts nothing is worse than none.
  defp errors_tests(errors) do
    quote do
      describe "conformance: the error vocabulary" do
        setup do
          %{provider: @conformance_provider}
        end

        test "an unknown string and nil parse to nil" do
          errors = unquote(errors)

          assert errors.parse("brand_new_error") == nil
          assert errors.parse(nil) == nil
        end

        test "http_error/3 on an unknown code is :http and keeps the code", context do
          assert context.provider.http_error(400, [], "").type == :http

          assert %{type: :http, provider_code: "brand_new_error"} =
                   context.provider.http_error(400, [], error_body("brand_new_error"))
        end
      end

      defp error_body(type), do: JSON.encode!(%{"error" => %{"type" => type}})
    end
  end

  @doc """
  Returns every callback the behaviour declares, less the optional ones.

  ## Examples

      iex> {:name, 0} in Pea.API.Provider.ConformanceTest.required_callbacks()
      true

      iex> {:request, 3} in Pea.API.Provider.ConformanceTest.required_callbacks()
      true
  """
  @spec required_callbacks() :: [{atom(), arity()}]
  def required_callbacks do
    Provider.behaviour_info(:callbacks) --
      Provider.behaviour_info(:optional_callbacks)
  end

  @doc """
  Builds the model the suite drives the provider with.

  Its id names no real model. `opts` becomes the model's `opts`.

  ## Examples

      iex> Pea.API.Provider.ConformanceTest.conformance_model(Pea.API.LocalMessages).provider
      Pea.API.LocalMessages

      iex> Pea.API.Provider.ConformanceTest.conformance_model(Pea.API.LocalMessages).opts
      []
  """
  @spec conformance_model(module(), keyword()) :: Pea.Model.t()
  def conformance_model(provider, opts \\ []) do
    Model.new(provider, "pea-conformance-#{provider.name()}", opts)
  end

  @doc """
  Asserts that `config :pea, provider, credentials:` is unset in the test env.

  The suite's no-credentials tests read that key through `c:Pea.API.Provider.credentials/1`.
  """
  @spec assert_unconfigured!(module()) :: :ok
  def assert_unconfigured!(provider) do
    case Pea.Config.provider(provider, :credentials) do
      nil ->
        :ok

      _set ->
        raise ExUnit.AssertionError,
          message:
            "config :pea, #{inspect(provider)}, credentials: is set in the test env;" <>
              " the conformance suite expects it unset"
    end
  end

  @doc """
  Builds the one-message context `request/3` is checked with.
  """
  @spec conformance_context() :: Pea.API.Context.t()
  def conformance_context do
    Context.new(system: "Answer briefly.", messages: [Message.user("hi")])
  end

  @doc """
  Asserts that `module` declares `behaviour` and exports every callback it names.

  `label` names the call that produced `module`, for the failure message.
  """
  @spec assert_implements!(module(), module(), String.t()) :: :ok
  def assert_implements!(module, behaviour, label) do
    Code.ensure_loaded!(module)
    declared = module.module_info(:attributes)[:behaviour] || []

    if behaviour not in declared do
      raise ExUnit.AssertionError,
        message:
          "#{label} names #{inspect(module)}, which does not declare " <>
            "@behaviour #{inspect(behaviour)}"
    end

    for {name, arity} <- behaviour.behaviour_info(:callbacks),
        not function_exported?(module, name, arity) do
      raise ExUnit.AssertionError,
        message: "#{inspect(module)} is missing #{name}/#{arity}"
    end

    :ok
  end

  @doc """
  Replays a captured response body through `model`'s provider one byte at a time.

  Returns `{events, message}`. `events` is everything an owner would have received,
  terminal event included. `message` is the message the terminal event carries. The
  decoder is flushed at the end of the body.
  """
  @spec replay(Pea.Model.t(), Path.t()) :: {[Event.t()], Message.Assistant.t()}
  def replay(%Pea.Model{provider: provider} = model, path) do
    chunks = for <<byte <- File.read!(path)>>, do: <<byte>>
    {decoder_module, decoder} = provider.decoder(model)
    {translator_module, translator} = provider.translator(model)

    {events, decoder, translator} =
      Enum.reduce(chunks, {[], decoder, translator}, fn chunk, {events, decoder, translator} ->
        {:ok, decoded, decoder} = decoder_module.decode(decoder, chunk)
        {:ok, emitted, translator} = translator_module.translate(translator, decoded)

        # Prepended per chunk and flattened once, because there is one chunk per byte
        # of the file: appending here re-walks the whole accumulator that many times.
        {[emitted | events], decoder, translator}
      end)

    {flushed, _decoder} = decoder_module.flush(decoder)
    {:ok, tail, translator} = translator_module.translate(translator, flushed)

    terminal = translator_module.finish(translator, nil)
    events = Enum.concat(Enum.reverse([[terminal], tail | events]))

    {events, message_of(terminal)}
  end

  defp message_of({:message_end, _reason, message}), do: message
  defp message_of({:error, _kind, message, _error}), do: message
end
