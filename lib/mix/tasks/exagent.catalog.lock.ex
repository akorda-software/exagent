defmodule Mix.Tasks.Exagent.Catalog.Lock do
  use Mix.Task

  @shortdoc "Record the active durable agent definition before deployment"
  @moduledoc stability: :candidate
  @moduledoc """
  Record the active durable agent definition in `priv/exagent/catalog.lock`.

  **Stability — Candidate.**

      mix exagent.catalog.lock
      mix exagent.catalog.lock --check

  Configure `:exagent_catalog_lock` under the host application with an MFA
  returning `{active_reference, catalog}`. The Phoenix chat generator sets this
  configuration. The callback must work without starting the host application.
  The task initializes stock ReqLLM locally with dotenv loading disabled.

  Commit the lock after you retain earlier definitions and refresh the file.
  With `--check` the compiled host is inspected without writing the file.
  """

  alias ExAgent.Mix.CatalogLock

  @impl true
  def run(args) when args in [[], ["--check"]] do
    app = Mix.Project.config()[:app] || Mix.raise("Run this task in a consumer Mix project.")

    result =
      case args do
        [] ->
          Mix.Task.run("compile")
          CatalogLock.write(app)

        ["--check"] ->
          Mix.Task.run("loadpaths", ["--no-deps-check", "--no-archives-check"])
          CatalogLock.check(app)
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
end
