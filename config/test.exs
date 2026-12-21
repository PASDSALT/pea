import Config

# Fail fast in tests rather than hanging for a minute.
config :pea, receive_timeout: 1_000

# Every provider on its default host, whatever the developer's shell says: the
# `!= :test` guard in runtime.exs keeps ambient PEA_*_BASE_URL out.
config :pea, Pea.API.LocalMessages, base_url: nil
config :pea, Pea.API.LlamaCpp, base_url: nil
