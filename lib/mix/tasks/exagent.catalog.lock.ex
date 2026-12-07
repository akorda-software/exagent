defmodule Mix.Tasks.Exagent.Catalog.Lock do
  use Mix.Task

  @shortdoc "Record the active durable agent definition before deployment"
  @moduledoc stability: :stable, mix_switches: [check: :boolean]
  @moduledoc """
  Record the active durable agent definition in `priv/exagent/catalog.lock`.

  **Stability — Stable.**

      mix exagent.catalog.lock
      mix exagent.catalog.lock --check

  Configure `:exagent_catalog_lock` under the host application with an MFA
  returning `{active_reference, catalog}`. The Phoenix chat generator sets this
  configuration. Generated background workers register the same kind of
  callback under `:exagent_background_catalogs`. The lock protects the active
  reference from each catalogue and preserves previously locked entries.
  Callbacks must work without starting the host application.
  A failed callback reports its exception type. Bounded `ArgumentError` and
  `RuntimeError` messages have nested callback argument strings redacted.
  The task initializes stock ReqLLM locally with dotenv loading disabled.

  Commit the lock after you retain earlier definitions and refresh the file.
  Before the first deployment, you can delete a draft lock and run this task
  again. Once a definition has been deployed or used for durable runs or jobs
  you intend to keep, retain its entry and refresh the lock in place.
  With `--check` the compiled host is inspected without writing the file.
  The task warns when a checked definition contains unpinned MCP tools.
  """

  alias ExAgent.Mix.CatalogLock

  @impl true
  def run(args) when args in [[], ["--check"]] do
    app = Mix.Project.config()[:app] || Mix.raise("Run this task in a consumer Mix project.")

    result =
      case args do
        [] ->
          unless Path.dirname(Mix.Project.project_file()) == File.cwd!() do
            Mix.raise("Run mix exagent.catalog.lock from the active Mix project root.")
          end

          Mix.Task.run("compile")
          CatalogLock.write(app, "priv/exagent/catalog.lock", &warn_unpinned/1)

        ["--check"] ->
          Mix.Task.run("loadpaths", ["--no-deps-check", "--no-archives-check"])
          CatalogLock.check(app, "priv/exagent/catalog.lock", &warn_unpinned/1)
      end

    case result do
      {:ok, _} ->
        if args == [], do: Mix.shell().info("Recorded priv/exagent/catalog.lock")
        :ok

      {:error, reason} ->
        Mix.raise(CatalogLock.action(reason))
    end
  end

  def run(_), do: Mix.raise("Use mix exagent.catalog.lock [--check].")

  defp warn_unpinned(names) do
    Mix.shell().error(
      "Unpinned MCP tools in the deployment catalogue #{inspect(names)}. " <>
        "Capture their declarations with mix exagent.mcp.lock ENDPOINT."
    )
  end
end
