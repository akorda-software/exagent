defmodule ExAgentAsh.MixProject do
  use Mix.Project

  @source_url "https://github.com/akorda-software/exagent"
  @package_path "integrations/exagent_ash"

  def project do
    [
      app: :exagent_ash,
      version: "0.1.0",
      elixir: "~> 1.18",
      description: "Authorized Ash actions as ExAgent tools with durable approval for writes.",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url <> "/tree/main/" <> @package_path},
        files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
      ],
      name: "ExAgentAsh",
      source_url: @source_url,
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md"],
        source_url_pattern: @source_url <> "/blob/main/" <> @package_path <> "/%{path}#L%{line}"
      ],
      consolidate_protocols: Mix.env() != :test,
      dialyzer: [
        plt_add_apps: [:mix, :igniter],
        plt_local_path: System.get_env("EXAGENT_DIALYZER_LOCAL_PLT"),
        plt_core_path: System.get_env("EXAGENT_DIALYZER_CORE_PLT")
      ],
      deps: [
        exagent(),
        {:ash, "~> 3.42 and >= 3.42.1"},
        {:igniter, "== 0.8.0 or ~> 0.8 and >= 0.8.4", optional: true, runtime: false},
        {:jason, "~> 1.4"},
        {:simple_sat, "~> 0.1", only: :test},
        {:dialyxir, "~> 1.4.8", only: [:dev, :test], runtime: false},
        {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
      ]
    ]
  end

  defp exagent do
    # The Hex tarball omits the checkout test helper and always uses the Hex requirement.
    if System.get_env("EXAGENT_ASH_HEX") != "1" and
         File.regular?(Path.join(__DIR__, "test/test_helper.exs")) do
      {:exagent, path: "../.."}
    else
      {:exagent, "~> 3.0"}
    end
  end
end
