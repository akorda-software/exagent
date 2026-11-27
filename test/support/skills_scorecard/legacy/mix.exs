defmodule OrderDesk.MixProject do
  use Mix.Project

  def project do
    [
      app: :order_desk,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [
        {:exagent, path: "vendor/exagent-2.3.0"},
        {:ecto_sql, "~> 3.14"},
        {:postgrex, "~> 0.23.0"},
        {:igniter, "~> 0.8"}
      ]
    ]
  end

  def application, do: [mod: {OrderDesk.Application, []}, extra_applications: [:logger]]
end
