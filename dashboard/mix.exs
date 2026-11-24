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
      package: package(),
      description: "A Phoenix LiveDashboard page for the processes of ExAgent.",
      name: "ExAgent Dashboard",
      source_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      exagent(),
      {:phoenix_live_dashboard, "~> 0.9"},
      {:lazy_html, "~> 0.1", only: :test}
    ]
  end

  # The repository builds against the sibling core. A Hex build of this
  # package sets EXAGENT_DASHBOARD_HEX=1 to depend on the published release.
  defp exagent do
    if System.get_env("EXAGENT_DASHBOARD_HEX") == "1",
      do: {:exagent, "~> 3.0"},
      else: {:exagent, path: ".."}
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url <> "/tree/main/dashboard"},
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end
end
