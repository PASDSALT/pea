defmodule Pea.MixProject do
  use Mix.Project

  def project do
    [
      app: :pea,
      version: "0.2.0",
      description:
        "Build Elixir agents with streaming model responses, tool calls, subagents and persistent sessions.",
      source_url: "https://github.com/PASDSALT/pea",
      package: [
        licenses: ["MIT"],
        links: %{
          "GitHub" => "https://github.com/PASDSALT/pea",
          "Changelog" => "https://github.com/PASDSALT/pea/blob/main/CHANGELOG.md"
        },
        files:
          ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs guides priv/codemode/prelude.js)
      ],
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: dialyzer(),
      aliases: aliases(),
      name: "Pea",
      docs: &docs/0
    ]
  end

  def cli do
    # `mix check` runs `mix test`, which must not run in :dev.
    [preferred_envs: [check: :test]]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Pea.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:finch, "~> 0.23.0"},
      {:castore, "~> 1.0"},
      {:uniq, "~> 0.6.3"},
      {:telemetry, "~> 1.4"},
      {:nimble_options, "~> 1.1"},
      {:jsv, "~> 0.28.3"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.3", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.4", only: [:dev, :test]}
    ]
  end

  # The gate every step has to pass. Dialyzer is last because it's the slowest.
  defp aliases do
    [
      check: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "docs --warnings-as-errors",
        "test",
        "dialyzer"
      ]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v0.2.0",
      # `mix check` builds docs in :test, where test/support is compiled in.
      filter_modules: fn mod, _meta -> not String.starts_with?(inspect(mod), "Pea.Test.") end,
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guides/getting-started/build-a-code-reading-agent.md",
        "guides/howtos/how-to-run-an-agent-session.md",
        "guides/howtos/how-to-steer-a-running-session.md",
        "guides/howtos/how-to-run-a-session-in-an-env.md",
        "guides/howtos/how-to-write-an-env-driver.md",
        "guides/howtos/how-to-write-a-tool.md",
        "guides/howtos/how-to-batch-tool-calls-with-codemode.md",
        "guides/howtos/how-to-implement-a-codemode-runtime.md",
        "guides/howtos/how-to-run-a-background-task.md",
        "guides/howtos/how-to-write-a-background-task.md",
        "guides/howtos/how-to-send-a-notification.md",
        "guides/howtos/how-to-run-a-subagent.md",
        "guides/howtos/how-to-write-a-storage-adapter.md",
        "guides/howtos/how-to-buffer-storage-writes.md",
        "guides/howtos/how-to-call-a-model-directly.md",
        "guides/howtos/how-to-send-and-read-images.md",
        "guides/howtos/how-to-implement-a-new-provider.md",
        "guides/howtos/how-to-set-up-credentials.md",
        "guides/howtos/how-to-configure-compaction.md",
        "guides/howtos/how-to-configure-retries.md",
        "guides/howtos/how-to-write-a-compaction-strategy.md",
        "guides/topics/the-session-log-and-context.md",
        "guides/topics/core-and-runtime.md",
        "guides/topics/environments.md",
        "guides/reference/codemode-runtime-protocol.md"
      ],
      groups_for_extras: [
        Tutorials: ~r"guides/getting-started/",
        "How-to guides": ~r"guides/howtos/",
        Topics: ~r"guides/topics/",
        Reference: ~r"guides/reference/"
      ],
      groups_for_modules: [
        Harness: [Pea, ~r/^Pea\.Runtime(\.|$)/],
        "Sessions & storage": [~r/^Pea\.Session(\.|$)/, ~r/^Pea\.Storage(\.|$)/],
        Tools: [~r/^Pea\.Tool(\.|$)/, Pea.Shell],
        "Background tasks": [Pea.BackgroundTask, Pea.BackgroundTask.Context],
        Compactor: [~r/^Pea\.Compactor(\.|$)/],
        Env: [~r/^Pea\.Env(\.|$)/],
        Core: [~r/^Pea\.Core(\.|$)/],
        "Shared vocabulary": [
          ~r/^Pea\.Config(\.|$)/,
          ~r/^Pea\.Content(\.|$)/,
          ~r/^Pea\.Error(\.|$)/,
          ~r/^Pea\.Message(\.|$)/,
          ~r/^Pea\.Model$/,
          ~r/^Pea\.Retry$/,
          ~r/^Pea\.Usage(\.|$)/
        ],
        Testing: [
          Pea.API.Provider.ConformanceTest,
          Pea.BackgroundTask.ConformanceTest,
          Pea.Codemode.ConformanceTest,
          Pea.API.LoopbackServer
        ],
        "Provider internals": [~r/^Pea\.API\./]
      ]
    ]
  end

  defp dialyzer do
    [
      plt_file: {:no_warn, "priv/plts/project.plt"},
      plt_core_path: "priv/plts",
      plt_add_apps: [:mix, :ex_unit],
      flags: [:error_handling, :unmatched_returns, :extra_return, :missing_return]
    ]
  end
end
