defmodule KinoExAgent.MixProject do
  use Mix.Project

  @source_url "https://github.com/akorda-software/exagent"

  def project do
    [
      app: :kino_exagent,
      version: "0.2.0",
      elixir: "~> 1.18",
      description: "Livebook views for ExAgent runs, events, and conversations.",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url <> "/tree/main/integrations/kino_exagent"},
        files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
      ],
      name: "KinoExAgent",
      source_url: @source_url,
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md"],
        source_url_pattern: @source_url <> "/blob/main/integrations/kino_exagent/%{path}#L%{line}"
      ],
      dialyzer: [
        plt_local_path: System.get_env("EXAGENT_DIALYZER_LOCAL_PLT"),
        plt_core_path: System.get_env("EXAGENT_DIALYZER_CORE_PLT")
      ],
      deps: [
        exagent(),
        {:kino, "~> 0.19.1"},
        {:dialyxir, "~> 1.4.8", only: [:dev, :test], runtime: false},
        {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
      ]
    ]
  end

  defp exagent do
    # The test helper is only present in the checkout. Hex previews use the published requirement.
    if System.get_env("EXAGENT_KINO_HEX") != "1" and
         File.regular?(Path.join(__DIR__, "test/test_helper.exs")) do
      {:exagent, path: "../.."}
    else
      # Raise to ~> 3.1 with the root 3.1.0 release-prep bump so the
      # development TAR consumer can still check both packages together.
      {:exagent, "~> 3.0"}
    end
  end
end
