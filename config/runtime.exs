import Config

# The one place the environment is read. Each provider's credentials struct goes
# under `config :pea, <Provider>, credentials:` and `Pea.API.Credentials.resolve/2`
# reads it when the model carries no `:credentials` of its own. The library never
# reads the OS environment itself. An empty variable counts as unset.
#
# The `!= :test` guard is load-bearing. runtime.exs runs for every environment,
# *after* test.exs, so without it an ambient variable in the developer's shell
# would silently override the test config and results would depend on whose
# machine the suite ran on.
if config_env() != :test do
  config :pea, Pea.API.LocalMessages, base_url: System.get_env("PEA_LOCAL_MESSAGES_BASE_URL")

  case System.get_env("PEA_LOCAL_MESSAGES_API_KEY") do
    key when is_binary(key) and key != "" ->
      config :pea, Pea.API.LocalMessages,
        credentials: %Pea.API.LocalMessages.Credentials{token: key}

    _ ->
      :ok
  end

  config :pea, Pea.API.LlamaCpp, base_url: System.get_env("PEA_LLAMA_BASE_URL")

  case System.get_env("LLAMA_API_KEY") do
    key when is_binary(key) and key != "" ->
      config :pea, Pea.API.LlamaCpp, credentials: %Pea.API.LlamaCpp.Credentials{token: key}

    _ ->
      :ok
  end
end

# No PEA_DEFAULT_PROVIDER or PEA_DEFAULT_MODEL. Naming a provider in an
# environment variable took a table mapping four short names to modules — the one
# place left in Pea that turned a name into a module — and a variable holding a
# bare id could not say which service serves it. A caller names both together, in
# code: `model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")`.
# A host that reads its own model choice out of the environment does so where it
# builds that pair.
