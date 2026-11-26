defmodule Mix.Tasks.Exagent.Doctor do
  use Mix.Task

  @shortdoc "Inspect a consumer's ExAgent installation without starting it"
  @moduledoc """
  Inspect the local model catalogue, transport, optional dependencies and host runtime.

      mix exagent.doctor --model openai:gpt-4o --profile auto
      mix exagent.doctor --model test --json

  The task never starts the host or calls a provider. To inspect running processes,
  call `Mix.Tasks.Exagent.Doctor.run(["--json"])` in an already running Mix application.
  Declare per-host targets under `config :my_app, :exagent_doctor`, using the same
  `:store` descriptor, `:conversations` supervisor name and `:mcp_finch` child
  options as the application. Compile the host before running the CLI.
  An optional `--check-store` checks the snapshot and header columns through
  an already running PostgreSQL Repo. It also checks the segment columns and
  cascading reference for a Store configured with `segments: true`. These
  queries validate the schema for the configured descriptor without probing
  stored bodies. A successful check covers that descriptor on the connected
  Repo. Verify that every Server, Session and durable Jobs worker with access
  to a table that holds segmented bodies enables `segments: true`.
  For C7, `--check-run-headers` verifies the PostgreSQL migration 4 column and
  index, then compares stored headers with their journals across namespaces.
  This check is read-only and its cost depends on the journal sizes.
  See the troubleshooting guide.

  A missing required check exits nonzero. Optional packages and unverified
  runtime checks are informational. JSON reports have schema version 1.
  """

  @switches [
    model: [:string, :keep],
    profile: [:string, :keep],
    json: [:boolean, :keep],
    check_store: [:boolean, :keep],
    check_run_headers: [:boolean, :keep]
  ]

  @impl true
  def run(args) do
    {cli, rest, invalid} = OptionParser.parse(args, strict: @switches)

    unless rest == [] and invalid == [] and Keyword.keys(cli) == Enum.uniq(Keyword.keys(cli)),
      do:
        Mix.raise(
          "Use --model MODEL, --profile PROFILE, --json, --check-store or --check-run-headers."
        )

    app = Mix.Project.config()[:app] || Mix.raise("Run mix exagent.doctor in a consumer project.")
    Mix.Task.run("loadpaths", ["--no-deps-check", "--no-archives-check"])
    host = Application.get_env(app, :exagent_doctor, [])

    unless Keyword.keyword?(host) and
             Keyword.keys(host) -- [:model, :profile, :store, :conversations, :mcp_finch] == [],
           do: Mix.raise("Check the host's :exagent_doctor configuration keys.")

    opts = Keyword.merge(host, cli)
    report = ExAgent.Mix.Doctor.report(app, opts)

    if opts[:json] do
      Mix.shell().info(Jason.encode!(report))
    else
      Enum.each(report.checks, fn row ->
        details = if map_size(row.details) == 0, do: "", else: " " <> Jason.encode!(row.details)
        Mix.shell().info("[#{row.status}] #{row.id}  #{row.action}#{details}")
      end)
    end

    if report.status == :missing, do: Mix.raise("ExAgent installation checks failed.")
  end
end
