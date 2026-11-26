defmodule KinoExAgent.MixProject do
  use Mix.Project

  def project do
    [
      app: :kino_exagent,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:exagent, path: "../.."}, {:kino, "~> 0.19.1"}]
    ]
  end
end
