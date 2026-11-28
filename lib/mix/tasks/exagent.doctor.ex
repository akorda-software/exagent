defmodule Mix.Tasks.Exagent.Doctor do
  use Mix.Task
  alias ExAgent.Store

  @shortdoc "Inspect a consumer's ExAgent installation without starting it"
  @moduledoc stability: :stable
  @moduledoc candidate_options: [
               :catalogue_max_age_days,
               :check_catalog,
               :check_mcp_lock,
               :check_recovery,
               :files_api,
               :stored_responses,
               :base_url,
               :service_tier
             ],
             candidate_variants: [
               :catalog_checks,
               :mcp_lock_check,
               :model_lifecycle,
               :provider_redirect,
               :provider_retention,
               :service_tier_retirement,
               :store_upgrade
             ]
  @moduledoc """
  Inspect the local model catalogue, transport, optional dependencies and host runtime.

  **Stability — Stable.**

      mix exagent.doctor --model openai:gpt-4o --profile auto
      mix exagent.doctor --model test --json

  The task leaves the host stopped and never calls a provider. To inspect running processes,
  call `Mix.Tasks.Exagent.Doctor.run(["--json"])` in an already running Mix application.
  For the selected model, an optional `model.lifecycle` warning reports retirement
  or a scheduled retirement date from the installed LLMDB catalogue.
  The required `json.jason_decimal` check exercises Jason's installed Decimal decoder.
  The optional `model.catalogue` row reports the installed LLMDB version and
  local snapshot generation date. It warns when the snapshot is older than
  `--catalogue-max-age-days` (default 30). Set `:catalogue_max_age_days` in the
  host configuration for a persistent threshold. A `model.provider_redirect`
  warning names a known provider-side redirect of the selected model.
  Pass `--files-api` or `--stored-responses` to report the provider's separate
  retention policy for those features. Set `:files_api` or
  `:stored_responses` to true in the host configuration for persistent checks.

  The optional `model.service_tier_retirement` warning checks `--service-tier`
  (`service_tier:` in host configuration) for the affected OpenAI models.
  Doctor uses `--base-url` (`base_url:` in configuration) or the effective
  ReqLLM endpoint to identify OpenAI EU data residency.
  Declare per-host targets under `config :my_app, :exagent_doctor`, using the same
  `:store` descriptor, `:conversations` supervisor name and `:mcp_finch` child
  options as the application. Compile the host before running the CLI.
  An optional `--check-store` checks the snapshot, continuation and admission
  receipt schemas through the configured Repo. It also checks the segment columns
  and cascading reference when `segments: true`. The CLI temporarily starts an
  inactive PostgreSQL Repo for `--check-store` or `--check-recovery`.
  These checks cover the configured descriptor without reading conversation
  bodies. Doctor reports the pending unified migration, the Store's write
  format level and the installed binary's reader level.
  For C7, `--check-run-headers` also compares stored headers with their journals
  across namespaces. This check is read-only and its cost depends on the
  journal sizes.
  For supervised PostgreSQL recovery, `--check-recovery` verifies the recovery
  index and that claimed runs have a lease projection on the configured table.
  It reads headers and lease keys without loading journal bodies.
  With a scoped `:store` or a list of `:catalog_scopes`, and a `:catalog`,
  `--check-catalog` reads run headers and warns about missing versions.
  `--check-catalog-lock` verifies the deployment lock for the configured
  `:exagent_catalog_lock` target without starting the host.
  `--check-mcp-lock` verifies canonical files under `priv/exagent/mcp/`
  and requires a lock for each endpoint in `:exagent_mcp_lock`. This check
  reads local files without connecting or invoking endpoint callbacks.
  Configure `:jobs_repo` with the Repo used by Jobs.Durable. The read-only
  `--check-jobs` verifies the admission table on that Repo's search path.
  For shared PostgreSQL quota, configure `:quota_repo` with the Repo used
  by the adapter. `--check-quota` checks the quota tables, columns and indexes,
  including the `settled` column's nullability and default, without reading any
  quota records.
  See the troubleshooting guide.

  After printing a report with a missing required check, `run/1` raises
  `Mix.Error`. The CLI exits nonzero in that case. Optional packages and
  unverified runtime checks are informational. JSON reports have schema version 1.
  """

  @switches [
    model: [:string, :keep],
    profile: [:string, :keep],
    files_api: [:boolean, :keep],
    stored_responses: [:boolean, :keep],
    base_url: [:string, :keep],
    service_tier: [:string, :keep],
    catalogue_max_age_days: [:integer, :keep],
    json: [:boolean, :keep],
    check_store: [:boolean, :keep],
    check_run_headers: [:boolean, :keep],
    check_recovery: [:boolean, :keep],
    check_catalog: [:boolean, :keep],
    check_catalog_lock: [:boolean, :keep],
    check_mcp_lock: [:boolean, :keep],
    check_jobs: [:boolean, :keep],
    check_quota: [:boolean, :keep]
  ]
  @moduledoc mix_switches: @switches

  @impl true
  def run(args) do
    {cli, rest, invalid} = OptionParser.parse(args, strict: @switches)

    unless rest == [] and invalid == [] and Keyword.keys(cli) == Enum.uniq(Keyword.keys(cli)),
      do:
        Mix.raise(
          "Use --model MODEL, --profile PROFILE, --files-api, --stored-responses, --base-url URL, --service-tier TIER, --catalogue-max-age-days DAYS, --json, --check-store, --check-run-headers, --check-recovery, --check-catalog, --check-catalog-lock, --check-mcp-lock, --check-jobs or --check-quota."
        )

    app = Mix.Project.config()[:app] || Mix.raise("Run mix exagent.doctor in a consumer project.")
    Mix.Task.run("loadpaths", ["--no-deps-check", "--no-archives-check"])
    host = Application.get_env(app, :exagent_doctor, [])

    unless Keyword.keyword?(host) and
             Keyword.keys(host) --
               [
                 :model,
                 :profile,
                 :files_api,
                 :stored_responses,
                 :base_url,
                 :service_tier,
                 :catalogue_max_age_days,
                 :store,
                 :catalog,
                 :catalog_scopes,
                 :conversations,
                 :mcp_finch,
                 :quota_repo,
                 :jobs_repo
               ] ==
               [],
           do: Mix.raise("Check the host's :exagent_doctor configuration keys.")

    opts = Keyword.merge(host, cli)
    report = report(app, opts)

    if opts[:json] do
      Mix.shell().info(Jason.encode!(report))
    else
      Enum.each(report.checks, fn row ->
        details = if map_size(row.details) == 0, do: "", else: " " <> Jason.encode!(row.details)
        Mix.shell().info("[#{row.status}] #{row.id}  #{row.action}#{details}")
      end)

      counts = Enum.frequencies_by(report.checks, & &1.status)
      missing = Map.get(counts, :missing, 0)
      unverified = Map.get(counts, :unverified, 0)

      Mix.shell().info(
        "ExAgent doctor: #{report.status} (#{missing} missing, #{unverified} unverified)"
      )
    end

    if report.status == :missing, do: Mix.raise("ExAgent installation checks failed.")
  end

  defp report(app, opts) do
    with true <- opts[:check_store] == true or opts[:check_recovery] == true,
         repo when is_atom(repo) and not is_nil(repo) <- postgres_repo(opts[:store]),
         nil <- Process.whereis(repo),
         {:ok, pid} <- start_probe_repo(repo) do
      try do
        ExAgent.Mix.Doctor.report(app, opts)
      after
        Supervisor.stop(pid)
      end
    else
      _ -> ExAgent.Mix.Doctor.report(app, opts)
    end
  end

  defp postgres_repo(%Store.Scope{store: store}), do: postgres_repo(store)

  defp postgres_repo({Store.Postgres, config}) do
    Store.Postgres.validate_config!(config)

    case config do
      {repo, _opts} -> repo
      repo -> repo
    end
  rescue
    ArgumentError -> nil
  end

  defp postgres_repo(_), do: nil

  defp start_probe_repo(repo) do
    with true <- Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0),
         Ecto.Adapters.Postgres <- repo.__adapter__(),
         {:ok, _} <- Application.ensure_all_started(:ecto_sql),
         {:ok, _} <- Application.ensure_all_started(:postgrex) do
      repo.start_link(pool_size: 1)
    end
  rescue
    _ -> :error
  end
end
