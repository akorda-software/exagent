defmodule ExAgentAsh.MixProject do
  use Mix.Project

  def project do
    [
      app: :exagent_ash,
      version: "0.1.0",
      elixir: "~> 1.18",
      consolidate_protocols: Mix.env() != :test,
      deps: [
        {:exagent, path: "../.."},
        {:ash, "~> 3.38"},
        {:jason, "~> 1.4"},
        {:simple_sat, "~> 0.1", only: :test}
      ]
    ]
  end
end
