import Config

# Compile-time defaults. No secrets here: credentials are read from
# `config :pea, <Provider>, credentials:`, which runtime.exs sets from the
# environment for dev and prod, and which stays unset for test.
config :pea,
  receive_timeout: 60_000,
  # How long a generation waits for a connection out of the pool Pea starts. The
  # pool itself is sized by `http_pools`, unset here so Pea's own values stand.
  # Both explained in Pea.API.HTTP.
  pool_timeout: 5_000

# A provider's own keys live under its module, read by Pea.Config.provider/3. A
# nil base_url means the provider's default host, http://127.0.0.1:8080 for
# llama.cpp. A provider package reads the same shape.
config :pea, Pea.API.LlamaCpp, base_url: nil

# There is no default model key. Which model a call goes to is the `:model` option
# it carries — `Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b")` — because an id
# means something only to the provider that serves it, and a configured pair would
# let a call name a model without saying which service answers it.

import_config "#{config_env()}.exs"
