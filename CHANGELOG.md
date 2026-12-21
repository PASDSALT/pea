# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-20

### Breaking Changes

- Replaced `Pea.API.LlamaCpp` (along with `Pea.API.LlamaCpp.Credentials` and
  `Pea.API.LlamaCpp.Errors`) with the generalized `Pea.API.LocalMessages`
  provider (`Pea.API.LocalMessages.Credentials` and
  `Pea.API.LocalMessages.Errors`), which streams from any local server
  implementing the Anthropic Messages SSE API (`POST /v1/messages`), such as
  [Splash](https://github.com/incoai/splash) or `llama-server`.
- Changed the default local server origin from `http://127.0.0.1:8080` to
  `http://127.0.0.1:8000` (Splash's default). To connect to `llama-server` on
  port `8080`, pass `base_url: "http://127.0.0.1:8080"` to `Pea.Model.new/3` or
  configure `config :pea, Pea.API.LocalMessages, base_url: "http://127.0.0.1:8080"`.
- Changed the provider identifier recorded in new session log entries from
  `"llama_cpp"` to `"local_messages"`.
- Updated Mix tasks (`mix pea.capture`, `mix pea.session`) to accept
  `--provider local_messages` instead of `--provider llama_cpp`, and updated
  this repository's `config/runtime.exs` to read `PEA_LOCAL_MESSAGES_BASE_URL`
  and `PEA_LOCAL_MESSAGES_API_KEY` instead of `PEA_LLAMA_BASE_URL` and
  `LLAMA_API_KEY`.

### Changed

- `Pea.API.LocalMessages` sends the `anthropic-version: 2023-06-01` header in
  addition to optional bearer-token authentication.
- Updated the README, tutorial, and guides to use `Pea.API.LocalMessages` and
  Splash as the default local quickstart.

## [0.1.1] - 2026-12-19

### Changed

- Added Hex package metadata (`description`, `source_url`, `package`) and ExDoc
  `source_ref` configuration.

## [0.1.0] - 2026-12-19

### Added

- Initial release of Pea, a modular LLM agent harness in Elixir.
