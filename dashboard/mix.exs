defmodule ExAgent.Dashboard.MixProject do
  use Mix.Project

  @source_url "https://github.com/akorda-software/exagent"
  @version "0.1.0"

  def project do
    [
      app: :exagent_dashboard,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      dialyzer: [
        plt_local_path: System.get_env("EXAGENT_DIALYZER_LOCAL_PLT"),
        plt_core_path: System.get_env("EXAGENT_DIALYZER_CORE_PLT")
      ],
      package: package(),
      description:
        "Inspect ExAgent conversations, durable runs, delegated pauses and usage in Phoenix LiveDashboard.",
      name: "ExAgent Dashboard",
      source_url: @source_url,
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md"],
        source_url_pattern: @source_url <> "/blob/main/dashboard/%{path}#L%{line}"
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      exagent(),
      {:phoenix_live_dashboard, "~> 0.8.7 or ~> 0.9"},
      {:phoenix, "~> 1.6.19 or ~> 1.7.26 or ~> 1.8 and >= 1.8.18", optional: true},
      {:phoenix_live_view, "~> 1.0.21 or ~> 1.1.35 or ~> 1.2 and >= 1.2.16"},
      # LiveView accepts both major versions. Keep the patched releases of each.
      {:phoenix_html, "~> 3.3 and >= 3.3.5 or ~> 4.4", optional: true},
      {:lazy_html, "~> 0.1 and >= 0.1.13", only: :test},
      {:ecto_sql, "~> 3.12", only: :test},
      {:postgrex, "~> 0.23.0", only: :test},
      {:dialyxir, "~> 1.4.8", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
    ]
  end

  # Local checkout development uses the sibling core. Packaged source and
  # Hex builds use the versioned dependency.
  defp exagent do
    if System.get_env("EXAGENT_DASHBOARD_HEX") != "1" and
         File.regular?(Path.expand("../lib/exagent.ex", __DIR__)),
       do: {:exagent, path: Path.expand("..", __DIR__)},
       else: {:exagent, "~> 3.1"}
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Dashboard source" => @source_url <> "/tree/main/dashboard"
      },
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end
end
