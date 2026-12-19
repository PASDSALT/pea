# One exclusion: `:llama_router` means "needs a llama-server on loopback and costs
# nothing". Nothing in this suite needs cloud credentials — each provider package
# carries its own `:live` suite and the credentials that go with it.
ExUnit.start(exclude: [:llama_router])
