# How to implement a new provider

This guide shows how to add a new LLM provider by implementing
`Pea.API.Provider`, either with the `Pea.API.Messages` macro for services that
speak the `/v1/messages` SSE format or by implementing the full provider
pipeline directly, and how to verify it with `Pea.API.Provider.ConformanceTest`.

## Implement a `/v1/messages`-compatible provider

If your provider uses the Anthropic `/v1/messages` request and SSE streaming
format, `use Pea.API.Messages` generates the `Pea.API.Provider` callbacks for
you. You only need to define a credentials module, an error mapping module, and
the provider module itself.

### 1. Define the credentials module

Create a module that defines your credentials struct and implements
`Pea.API.Credentials`. Derive `Inspect` with `only: []` so secrets are never
printed in logs or stacktraces:

```elixir
defmodule MyApp.API.Acme.Credentials do
  @behaviour Pea.API.Credentials

  @derive {Inspect, only: []}
  @enforce_keys [:token]
  defstruct [:token]

  @type t :: %__MODULE__{token: String.t()}

  @impl Pea.API.Credentials
  def resolve do
    Pea.API.Credentials.resolve(MyApp.API.Acme, true)
  end
end
```

Pass `true` as the second argument to `Pea.API.Credentials.resolve/2` when
credentials are required, or `false` when the service allows unauthenticated
requests (such as a local server). See
[How to set up credentials](how-to-set-up-credentials.md).

### 2. Define the error mapping module

Create a module that implements `Pea.API.Errors` to map the provider's error
`type` strings onto `t:Pea.Error.provider_type/0` atoms (`:context_overflow`,
`:rate_limited`, `:overloaded`, `:server_error`, or `:timeout`). Return `nil`
for any unrecognized code so Pea falls back to `Pea.API.Errors.from_status/1`
or `:http`:

```elixir
defmodule MyApp.API.Acme.Errors do
  @behaviour Pea.API.Errors

  @codes %{
    "context_length_exceeded" => :context_overflow,
    "rate_limit_error" => :rate_limited,
    "overloaded_error" => :overloaded,
    "server_error" => :server_error
  }

  @impl Pea.API.Errors
  def parse(raw), do: Map.get(@codes, raw)
end
```

### 3. Define the provider module

Create the provider module with `use Pea.API.Messages`:

```elixir
defmodule MyApp.API.Acme do
  use Pea.API.Messages,
    name: "acme",
    base_url: "https://api.acme.example",
    credentials: MyApp.API.Acme.Credentials,
    errors: MyApp.API.Acme.Errors,
    request_id_header: "x-acme-request-id"
end
```

`:credentials` and `:errors` default to `__MODULE__.Credentials` and
`__MODULE__.Errors` when omitted.

By default, `Pea.API.Messages` sends `authorization: Bearer <token>` via
`Pea.API.Credentials.bearer/1` and posts to `<base_url>/v1/messages`. Override
`headers/2` or `url/1` if your provider expects different headers or paths:

```elixir
defmodule MyApp.API.Acme do
  use Pea.API.Messages,
    name: "acme",
    base_url: "https://api.acme.example"

  @impl true
  def headers(%MyApp.API.Acme.Credentials{token: token}, _opts) do
    [{"x-api-key", token}, {"anthropic-version", "2023-06-01"}]
  end
end
```

## Implement a custom wire format

If your provider uses a different request body, framing protocol, or event
schema, implement `Pea.API.Provider` and its response pipeline behaviours
directly:

1. **Framing decoder (`Pea.API.Decoder`)** — turns raw socket byte chunks into
   protocol frames via `c:Pea.API.Decoder.decode/2` and
   `c:Pea.API.Decoder.flush/1`. If the provider streams Server-Sent Events
   (`text/event-stream`), reuse `Pea.API.SSE.Decoder`.
2. **Event translator (`Pea.API.Translator`)** — translates decoded protocol
   frames into `t:Pea.API.Event.t/0` tuples (`{:text_delta, index, delta}`,
   `{:toolcall_delta, index, delta}`, etc.) and assembles the final
   `Pea.Message.Assistant` via `c:Pea.API.Translator.translate/2`,
   `c:Pea.API.Translator.put_request_id/2`, `c:Pea.API.Translator.message/1`,
   and `c:Pea.API.Translator.finish/2`.
3. **Provider facade (`Pea.API.Provider`)** — implements
   `c:Pea.API.Provider.name/0`, `c:Pea.API.Provider.credentials/1`,
   `c:Pea.API.Provider.request/3`, `c:Pea.API.Provider.decoder/1`,
   `c:Pea.API.Provider.translator/1`, `c:Pea.API.Provider.request_id/2`, and
   `c:Pea.API.Provider.http_error/3`.

Refer to `Pea.API.Provider`, `Pea.API.Decoder`, and `Pea.API.Translator` for the
exact callback specifications.

## Test the provider with ConformanceTest

Capture real streaming responses from your provider using `mix pea.capture`:

```sh
mix pea.capture --provider MyApp.API.Acme --model acme-chat
mix pea.capture --provider MyApp.API.Acme --model acme-chat --tools
```

Then add `Pea.API.Provider.ConformanceTest` to your test module to verify the
behaviour callbacks, credential handling, error mapping, and byte-by-byte
replay of your captured fixtures:

```elixir
defmodule MyApp.API.AcmeTest do
  use ExUnit.Case, async: true

  use Pea.API.Provider.ConformanceTest,
    provider: MyApp.API.Acme,
    errors: MyApp.API.Acme.Errors,
    captures: [
      "test/fixtures/acme.sse",
      "test/fixtures/acme_tools.sse"
    ]
end
```

If credentials are optional for your provider, pass
`credentials_required: false`. Refer to `Pea.API.Provider.ConformanceTest` for
all test suite options.
