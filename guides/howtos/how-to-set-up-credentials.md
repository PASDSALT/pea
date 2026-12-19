# How to set up credentials

This guide shows how to configure provider credentials globally in
`config/runtime.exs` or per model with `Pea.Model.new/3`, and how to handle
credential resolution errors. Pea never reads OS environment variables on its
own; you pass credentials structs explicitly via config or model options.

## Configure credentials in runtime.exs

In `config/runtime.exs`, read your API keys from the environment and store each
provider's credentials struct under `config :pea, <Provider>, credentials:`:

```elixir
import Config

config :pea, Pea.API.LlamaCpp,
  credentials: %Pea.API.LlamaCpp.Credentials{
    token: System.get_env("LLAMA_API_KEY")
  }

config :pea, MyApp.API.Acme,
  credentials: %MyApp.API.Acme.Credentials{
    token: System.fetch_env!("ACME_API_KEY")
  }
```

Every model created for that provider without an explicit `:credentials` option
automatically resolves the struct from application config:

```elixir
model = Pea.Model.new(MyApp.API.Acme, "acme-chat")
{:ok, session} = Pea.start_session(model: model)
```

A local `llama-server` running without `--api-key` requires no configuration;
`Pea.API.LlamaCpp.Credentials.resolve/0` returns `{:ok, nil}` and omits the
`authorization` header.

## Pass credentials to a single model

To override the application config for a specific session, subagent, or test,
pass the provider's credentials struct in the `:credentials` option of
`Pea.Model.new/3`:

```elixir
credentials = %Pea.API.LlamaCpp.Credentials{token: "sk-local-1"}

model =
  Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b",
    credentials: credentials
  )
```

Credentials structs derive `Inspect` with `only: []` so tokens are redacted
whenever a struct or model is inspected:

```elixir
inspect(%Pea.API.LlamaCpp.Credentials{token: "sk-local-1"})
#=> "#Pea.API.LlamaCpp.Credentials<...>"
```

## Handle missing or mismatched credentials

If a provider requires credentials and none are found in either the model's
`:credentials` option or application config, `Pea.API.stream/2` and
`Pea.API.collect/3` return `{:error, %Pea.Error{type: :missing_credentials}}`
before making an HTTP request:

```elixir
{:error, error} =
  Pea.API.collect(context, Pea.Model.new(MyApp.API.Acme, "acme-chat"))

error.type    #=> :missing_credentials
error.detail  #=> %{provider: MyApp.API.Acme}
```

Passing a credentials struct that belongs to a different provider returns the
same `:missing_credentials` error type with `:expected` and `:got` in `detail`:

```elixir
wrong = %Pea.API.LlamaCpp.Credentials{token: "sk-1"}
model = Pea.Model.new(MyApp.API.Acme, "acme-chat", credentials: wrong)

{:error, error} = Pea.API.collect(context, model)
error.detail  #=> %{expected: MyApp.API.Acme.Credentials, got: Pea.API.LlamaCpp.Credentials}
```

Refer to `Pea.API.Credentials` for the credential resolution contract, and see
[How to implement a new provider](how-to-implement-a-new-provider.md) to define
a credentials struct for your own provider.
