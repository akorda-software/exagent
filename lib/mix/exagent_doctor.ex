defmodule ExAgent.Mix.Doctor do
  @moduledoc false
  alias ExAgent.{
    Catalog,
    Continuation,
    ErrorProjection,
    Jobs,
    Model,
    Models,
    RateLimiter,
    Runtime,
    Store
  }

  @optional [
    ecto: Ecto,
    plug: Plug,
    telemetry_metrics: Telemetry.Metrics,
    opentelemetry_api: :opentelemetry,
    opentelemetry: :opentelemetry_sup,
    igniter: Igniter
  ]
  @catalogue_max_age_days 30
  # Google Gemini Developer API, Google AI Studio release notes 2026-11-02.
  @google_redirects %{
    "gemini-2.5-pro" => {"gemini-3.8-flash", ~D[2026-12-01]},
    "gemini-2.5-flash" => {"gemini-3.5-flash-lite", ~D[2026-12-01]}
  }
  # OpenAI API deprecations, announced 2026-11-18 for EU data residency.
  @eu_fast_shutdown ~D[2027-01-11]
  @eu_fast_models ~w(gpt-5.2 gpt-5.2-2025-12-11 gpt-5.4 gpt-5.4-2026-03-05
                     gpt-5.4-mini gpt-5.4-mini-2026-03-17)

  @spec report(atom(), keyword()) :: map()
  def report(app, opts) do
    max_age = Keyword.get(opts, :catalogue_max_age_days, @catalogue_max_age_days)

    unless is_integer(max_age) and max_age >= 0,
      do: Mix.raise("Doctor catalogue_max_age_days must be a nonnegative integer.")

    running = Enum.any?(Application.started_applications(), fn {name, _, _} -> name == app end)
    check_run_headers? = opts[:check_run_headers] == true

    probe =
      cond do
        opts[:check_store] == true -> :store
        check_run_headers? -> :run_headers
        true -> nil
      end

    store = store_checks(opts[:store], probe, running)

    checks =
      model_checks(opts[:model], opts[:profile], opts) ++
        provider_retention_checks(opts) ++
        [catalogue(max_age)] ++
        stock_transport() ++
        mcp(opts[:mcp_finch], running) ++
        [json_decimal()] ++
        optional_checks() ++
        store ++
        run_header_checks(opts[:store], store, check_run_headers?) ++
        recovery_checks(opts[:store], opts[:check_recovery] == true) ++
        catalog_checks(
          opts[:catalog_scopes] || opts[:store],
          opts[:catalog],
          opts[:check_catalog] == true
        ) ++
        catalog_lock_checks(app, opts[:check_catalog_lock] == true) ++
        mcp_lock_checks(app, opts[:check_mcp_lock] == true) ++
        jobs_checks(opts[:jobs_repo], opts[:check_jobs] == true) ++
        quota_checks(opts[:quota_repo], opts[:check_quota] == true) ++
        repo_checks(Application.get_env(app, :ecto_repos, []), running, store) ++
        [runtime(:server), conversations(opts[:conversations], running), runtime(:jobs)]

    failed = Enum.any?(checks, &(&1.required and &1.status == :missing))
    %{schema_version: 1, status: if(failed, do: :missing, else: :ok), checks: checks}
  end

  defp row(id, status, action, details \\ %{}, required \\ true),
    do: %{id: id, status: status, required: required, action: action, details: details}

  defp provider_retention_checks(opts) do
    files =
      if opts[:files_api] == true do
        [
          row(
            "model.provider_files_retention",
            :warning,
            "Files API uploads typically persist until deletion or configured expiry. Use the file IDs in the erasure receipt for provider deletion.",
            %{},
            false
          )
        ]
      else
        []
      end

    responses =
      if opts[:stored_responses] == true do
        [
          row(
            "model.provider_responses_retention",
            :warning,
            "OpenAI Responses defaults to 30 days of application state retention. Set storage explicitly and check the policy of the selected provider.",
            %{},
            false
          )
        ]
      else
        []
      end

    files ++ responses
  end

  defp catalogue(max_age) do
    _ = Application.load(:llm_db)
    version = Application.spec(:llm_db, :vsn)

    generated_at =
      case LLMDB.Store.snapshot() do
        %{meta: meta} -> meta[:source_generated_at]
        nil -> (LLMDB.Packaged.snapshot() || %{})["generated_at"]
      end

    age = catalogue_age(generated_at)

    {status, action} =
      cond do
        is_nil(age) -> {:unverified, "Check when the local LLMDB snapshot was generated."}
        age > max_age -> {:warning, "Refresh LLMDB and requalify the configured model profiles."}
        true -> {:ok, "Use the local snapshot date when checking provider changes."}
      end

    row(
      "model.catalogue",
      status,
      action,
      %{
        version: version && to_string(version),
        generated_at: if(is_binary(generated_at), do: generated_at),
        age_days: age,
        max_age_days: max_age
      },
      false
    )
  end

  defp catalogue_age(generated_at) when is_binary(generated_at) do
    with {:ok, timestamp, _} <- DateTime.from_iso8601(generated_at),
         age = Date.diff(Date.utc_today(), DateTime.to_date(timestamp)),
         true <- age >= 0 do
      age
    else
      _ -> nil
    end
  end

  defp catalogue_age(_), do: nil

  defp json_decimal do
    json = ExAgent.Tool.JSON

    if json.decimal_decoder?() do
      row("json.jason_decimal", :ok, "Keep Jason compiled with Decimal available.")
    else
      row("json.jason_decimal", :missing, json.decimal_decoder_repair())
    end
  end

  defp model_checks(nil, nil, _opts),
    do: [row("model.profile", :unverified, "Pass --model provider:model or --model test.")]

  defp model_checks(spec, profile, opts) do
    profile_opts =
      if profile in [nil, "auto", :auto], do: [], else: [profile: profile_atom(profile)]

    case resolve_catalogue(spec, profile_opts) do
      {:ok, %Models.Test{}} ->
        [
          row("model.profile", :ok, "Run the scripted model locally.", %{
            provider: :test,
            protocol: :in_process
          })
        ]

      {:ok, %Models.ReqLLM{model: resolved} = model} ->
        capabilities = Model.profile(model)

        [
          row("model.profile", :ok, "Use these declared capabilities for admission.", %{
            provider: resolved.provider,
            protocol: model.profile,
            tools: capabilities.supports_tools,
            native_output: capabilities.supports_json_schema_output,
            streaming: model.profile != :text_v1,
            catalogue_tools: get_in(resolved.capabilities || %{}, [:tools, :enabled]),
            catalogue_native_schema: get_in(resolved.capabilities || %{}, [:json, :schema]),
            catalogue_text_streaming: get_in(resolved.capabilities || %{}, [:streaming, :text])
          }),
          row(
            "model.r1_2",
            :unverified,
            "Run mix exagent.qualify --model <spec> on the deployment endpoint to check the mandatory {\"arguments\": object} envelope for tools.",
            %{tools: capabilities.supports_tools}
          ),
          model_credentials(resolved.provider)
        ] ++ model_warnings(resolved, opts)

      :unlisted ->
        [
          row(
            "model.profile",
            :unverified,
            "Qualify this model separately or select an entry in the local catalogue."
          )
        ] ++ redirect_checks(spec)

      {:invalid_profile, entry} ->
        invalid_profile() ++ model_warnings(entry, opts)

      _ ->
        invalid_profile()
    end
  rescue
    _ -> invalid_profile()
  end

  defp model_credentials(:ollama),
    do: row("model.credentials", :ok, "Stock Ollama Chat Completions requires no key.")

  defp model_credentials(provider) do
    env_var = to_string(ReqLLM.Keys.env_var_name(provider))

    {status, action} =
      cond do
        env_var == "" ->
          {:unverified, "Supply the provider key through the environment or the host adapter."}

        System.get_env(env_var) in [nil, ""] ->
          {:unverified, "Set #{env_var} or pass api_key: to the adapter."}

        true ->
          {:ok, "#{env_var} is set."}
      end

    row("model.credentials", status, action <> " Validity requires a separate provider check.")
  end

  defp model_warnings(model, opts),
    do: lifecycle_checks(model) ++ redirect_checks(model) ++ service_tier_checks(model, opts)

  defp service_tier_checks(%LLMDB.Model{provider: :openai} = model, opts) do
    id = model.provider_model_id || model.id
    tier = opts[:service_tier]

    with true <- id in @eu_fast_models,
         true <- tier in [:fast, :priority, "fast", "priority"],
         endpoint when is_binary(endpoint) <-
           ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model,
             base_url: opts[:base_url]
           ),
         {:ok, %URI{scheme: "https", host: host}} when is_binary(host) <- URI.new(endpoint),
         true <- String.downcase(host) == "eu.api.openai.com" do
      state =
        if Date.before?(Date.utc_today(), @eu_fast_shutdown), do: :scheduled, else: :effective

      [
        row(
          "model.service_tier_retirement",
          :warning,
          "Use service_tier: default for this model with EU data residency, or qualify GPT-6.2.",
          %{
            provider: :openai,
            model: id,
            service_tier: to_string(tier),
            data_residency: "eu",
            effective_at: Date.to_iso8601(@eu_fast_shutdown),
            state: state
          },
          false
        )
      ]
    else
      _ -> []
    end
  end

  defp service_tier_checks(_, _), do: []

  defp redirect_checks(%LLMDB.Model{provider: :google} = model),
    do: google_redirect(model.provider_model_id || model.id)

  defp redirect_checks("google:" <> id), do: google_redirect(id)
  defp redirect_checks({:google, id, []}), do: google_redirect(id)
  defp redirect_checks({:google, [{_, id}]}), do: google_redirect(id)
  defp redirect_checks(_), do: []

  defp google_redirect(id) do
    case @google_redirects do
      %{^id => {replacement, date}} ->
        state = if Date.before?(Date.utc_today(), date), do: :scheduled, else: :effective

        [
          row(
            "model.provider_redirect",
            :warning,
            "Select the replacement explicitly and qualify its capabilities and pricing.",
            %{
              provider: :google,
              model: id,
              replacement: replacement,
              effective_at: Date.to_iso8601(date),
              state: state
            },
            false
          )
        ]

      _ ->
        []
    end
  end

  defp lifecycle_checks(%LLMDB.Model{provider: provider, id: id}) do
    with {:ok, entry} <- LLMDB.model(provider, id) do
      lifecycle = entry.lifecycle || %{}
      retires_at = retirement_date(lifecycle[:retires_at])
      invalid_date? = not is_nil(lifecycle[:retires_at]) and is_nil(retires_at)
      status = LLMDB.Model.effective_status(entry)

      state =
        cond do
          status == "retired" -> :retired
          invalid_date? -> :invalid_retirement_date
          retires_at -> :retirement_scheduled
          status == "deprecated" -> :deprecated
          true -> nil
        end

      if state do
        details = %{
          provider: entry.provider,
          model: entry.id,
          state: state,
          retires_at: retires_at,
          replacement: lifecycle[:replacement]
        }

        details =
          if invalid_date?, do: Map.put(details, :invalid_retirement_date, true), else: details

        action =
          if invalid_date?,
            do: "Correct retires_at in the local catalogue using an ISO 8601 date or date-time.",
            else:
              "Review the local catalogue's retirement information and move to a supported model."

        [
          row("model.lifecycle", :warning, action, details, false)
        ]
      else
        []
      end
    else
      {:error, _} -> []
    end
  end

  defp retirement_date(date) when is_binary(date) do
    if match?({:ok, _}, Date.from_iso8601(date)) or
         match?({:ok, _, _}, DateTime.from_iso8601(date)),
       do: date
  end

  defp retirement_date(_), do: nil

  defp resolve_catalogue("test", []), do: Model.resolve("test")
  defp resolve_catalogue("test:" <> _ = spec, []), do: Model.resolve(spec)
  defp resolve_catalogue("test:" <> _, _), do: :invalid
  defp resolve_catalogue("test", _), do: :invalid

  defp resolve_catalogue({provider, id, []}, opts) when is_atom(provider) and is_binary(id),
    do: lookup({provider, id}, opts)

  defp resolve_catalogue({provider, [{key, id}]}, opts)
       when is_atom(provider) and key in [:id, :model] and is_binary(id),
       do: lookup({provider, id}, opts)

  # Explicit host descriptors do not invoke the stock string-ID fallback.
  defp resolve_catalogue(spec, opts) when is_map(spec), do: Model.resolve(spec, opts)
  defp resolve_catalogue(spec, opts) when is_binary(spec), do: lookup(spec, opts)
  defp resolve_catalogue(_, _), do: :invalid

  defp lookup(spec, opts) do
    entry =
      case Models.ReqLLM.ModelSpec.resolve_local(spec) do
        :not_local -> LLMDB.model(spec)
        result -> result
      end

    case entry do
      {:ok, model} ->
        case Model.resolve(model, opts) do
          {:ok, _} = result -> result
          {:error, _} -> {:invalid_profile, model}
        end

      {:error, :not_found} ->
        :unlisted

      {:error, _} ->
        :invalid
    end
  end

  defp profile_atom(profile) when is_binary(profile) do
    Code.ensure_loaded!(Models.ReqLLM)
    String.to_existing_atom(profile)
  end

  defp profile_atom(profile) when is_atom(profile), do: profile

  defp invalid_profile,
    do: [
      row(
        "model.profile",
        :missing,
        "Choose a resolvable provider:model and a compatible --profile (default auto)."
      )
    ]

  defp stock_transport do
    # In 1.31, the all-provider credential scan can open OAuth files. Select a
    # registered credential-free provider and retain only the shared Finch checks.
    running = Process.whereis(ReqLLM.Supervisor) != nil

    if Code.ensure_loaded?(ReqLLM.Doctor) and function_exported?(ReqLLM.Doctor, :run, 1) and
         (not running or :ollama in ReqLLM.Providers.list()) do
      %{"checks" => checks} = apply(ReqLLM.Doctor, :run, [[provider: :ollama]])

      for %{"layer" => "finch", "id" => id, "status" => status} <- checks do
        row(
          "req_llm." <> id,
          %{"ok" => :ok, "warning" => :unverified, "error" => :missing}[status],
          if(id == "finch.runtime",
            do: "Inspect the configured Finch in the running ReqLLM application.",
            else: "Use positive pool sizes/counts and supported HTTP protocols in :req_llm."
          )
        )
      end
    else
      [
        row(
          "req_llm.finch",
          :unverified,
          "Inspect the stock ReqLLM Finch configuration in this installation."
        )
      ]
    end
  end

  defp mcp(nil, _running),
    do: [
      row(
        "mcp.transport",
        :unverified,
        "For MCP HTTP, supply the application's :mcp_finch child options with HTTP/1-only pools.",
        %{},
        false
      )
    ]

  defp mcp(opts, running) do
    name = Keyword.fetch!(opts, :name)
    pools = Keyword.get(opts, :pools, %{})

    valid =
      is_atom(name) and name not in [nil, Req.Finch, ReqLLM.Application.finch_name()] and
        is_map(pools) and
        Enum.all?(pools, fn {_origin, pool} ->
          Keyword.get(pool, :protocols, [:http1]) == [:http1]
        end)

    if valid do
      [
        row("mcp.transport", :ok, "Pass this application's HTTP/1-only Finch to the MCP client."),
        named("mcp.finch", name, running, "Supervise the configured MCP Finch child.")
      ]
    else
      invalid_mcp()
    end
  rescue
    _ -> invalid_mcp()
  end

  defp invalid_mcp,
    do: [
      row(
        "mcp.transport",
        :missing,
        "Supply a dedicated Finch name and HTTP/1-only default and origin pools."
      )
    ]

  defp optional_checks do
    for {app, module} <- @optional do
      row(
        "dependency.#{app}",
        if(Code.ensure_loaded?(module), do: :ok, else: :missing),
        "Declare :#{app} in the host dependencies when using its integration.",
        %{},
        false
      )
    end
  end

  defp store_checks(%Store.Scope{store: store}, probe, running),
    do: store_checks(store, probe, running)

  defp store_checks(:ets, probe, running), do: store_checks(Store.normalize(:ets), probe, running)

  defp store_checks({Store.ETS, table}, probe, running)
       when is_atom(table) or is_reference(table) do
    ready = Store.ETS.capabilities(table).continuation == :atomic

    [
      row(
        "store.ets",
        availability(ready, running or not is_nil(probe)),
        "Supervise the Store.ETS owner for this table.",
        %{durability: :ephemeral}
      )
    ]
  end

  defp store_checks({Store.ETS, _}, _, _),
    do: [row("store.ets", :missing, "Pass the local Store.ETS table name or table identifier.")]

  defp store_checks({Store.Postgres, config}, probe, running) do
    repo =
      case config do
        {repo, _} -> repo
        repo -> repo
      end

    reachable = repo_row(repo, running)
    layout = postgres_layout(config)

    store =
      cond do
        layout == :invalid ->
          row(
            "store.postgres",
            :missing,
            "Use a Repo or {Repo, table: name, segments: boolean} with a valid table identifier."
          )

        is_nil(probe) ->
          row(
            "store.postgres",
            :unverified,
            "Run --check-store to verify the configured Store schema."
          )

        reachable.status != :ok ->
          row(
            "store.postgres",
            :missing,
            "Check the Repo configuration or run Doctor from the started host."
          )

        true ->
          postgres_read(config, layout, probe)
      end

    [reachable, store | migration_checks(config, repo, layout, probe, reachable.status)]
  end

  defp store_checks(nil, probe, _) do
    [
      row(
        "store.configuration",
        if(probe, do: :missing, else: :unverified),
        "For persistence, set :exagent_doctor, store: to the same descriptor used by the host."
      )
    ]
  end

  defp store_checks({mod, _}, probe, _) when is_atom(mod) do
    [
      row(
        "store.custom",
        if(probe, do: :missing, else: :unverified),
        "Use the custom Store's read-only health check."
      )
    ]
  end

  defp store_checks(_, _, _),
    do: [row("store.configuration", :missing, "Supply a supported Store descriptor.")]

  defp migration_checks(_, _, :invalid, _, _), do: []

  defp migration_checks(config, repo, _, :store, :ok) do
    table =
      case config do
        {_, opts} -> opts[:table] || "exagent_snapshots"
        _ -> "exagent_snapshots"
      end

    {:ok, {version, level}} =
      Store.protect(
        fn ->
          version = ExAgent.Migration.migrated_version(repo: repo, table: table)
          {:ok, {version, Store.format_level({Store.Postgres, config})}}
        end,
        :load
      )

    target = ExAgent.Migration.current_version()
    details = %{applied_version: version, target_version: target}

    {status, action, details} =
      cond do
        version < target ->
          {:warning, "Run mix exagent.upgrade and apply the generated Ecto migration.",
           Map.put(details, :pending_version, target)}

        version > target ->
          {:missing, "Use an ExAgent release that supports the applied schema.", details}

        true ->
          {:ok, "The unified ExAgent migration is applied.", details}
      end

    checks = [
      row("store.migration", status, action, details, status == :missing),
      format_check(level, version)
    ]

    if version in 1..target, do: checks ++ [maintenance_check(repo, table)], else: checks
  rescue
    _ ->
      [
        row(
          "store.migration",
          :unverified,
          "Check the unified migration and the Store table in the running Repo's search path.",
          %{target_version: ExAgent.Migration.current_version()},
          false
        )
      ]
  end

  defp migration_checks(_, _, _, _, _) do
    [
      row(
        "store.migration",
        :unverified,
        "Run --check-store with the Repo running to check for a pending migration.",
        %{target_version: ExAgent.Migration.current_version()},
        false
      )
    ]
  end

  defp maintenance_check(repo, table) do
    failures =
      for name <- Enum.uniq([table, "exagent_snapshots"]),
          {:error, reason} <-
            [
              Store.protect(
                fn -> Store.Postgres.check_retention_schema({repo, table: name}) end,
                :save
              )
            ] do
        %{table: name, error: ErrorProjection.diagnostic(reason)}
      end

    case failures do
      [] ->
        row("store.maintenance", :ok, "Retain the Store retention indexes.")

      failures ->
        row(
          "store.maintenance",
          :missing,
          "Check the Repo and restore the Store retention indexes from unified ExAgent migration 1.",
          %{failures: failures}
        )
    end
  end

  defp format_check({:ok, level}, version) do
    latest = Store.Format.latest()

    row(
      "store.format",
      :ok,
      "Finalize a higher level after every replica can read it.",
      %{write_level: level, reader_level: latest, enrolled: version > 0},
      false
    )
  end

  defp format_check({:error, {:unsupported_store_format, :store, level, supported}}, _) do
    row(
      "store.format",
      :missing,
      "Use a binary that supports the finalized format level.",
      %{write_level: level, reader_level: supported}
    )
  end

  defp format_check(_, _) do
    row("store.format", :unverified, "Check the configured table's format level.", %{}, false)
  end

  defp postgres_layout(config) do
    Store.Postgres.validate_config!(config)
  rescue
    ArgumentError -> :invalid
  end

  defp postgres_read(config, layout, probe) do
    with true <- Store.Postgres.snapshot_schema_readable?(config),
         :ok <- postgres_schema(config, probe) do
      row("store.postgres", :ok, "Retain the configured Repo and Store migrations.")
    else
      {:error, {:store_migration_required, version}} when version in 1..7 ->
        missing_store_schema("store.postgres", version)

      _ ->
        failed_read(layout)
    end
  catch
    _, _ -> failed_read(layout)
  end

  # Explicit journal verification checks this same schema before reading rows.
  defp postgres_schema(_config, :run_headers), do: :ok

  defp postgres_schema(config, :store) do
    with :ok <- Store.Postgres.check_run_header_schema(config),
         :ok <- Store.Postgres.check_admission_schema(config),
         :ok <- Store.Postgres.check_recovery_index(config),
         do: Store.Postgres.check_timer_schema(config)
  end

  defp failed_read(layout) do
    component =
      if layout == :segments,
        do: "Store SQL 3 for segment columns and cascade",
        else: "Store SQL 2 for snapshot headers"

    row(
      "store.postgres",
      :missing,
      "Check Repo connectivity and read permissions. Unified ExAgent migration 1 includes #{component}."
    )
  end

  defp run_header_checks(_, _, false), do: []

  defp run_header_checks(%Store.Scope{store: store}, checks, true),
    do: run_header_checks(store, checks, true)

  defp run_header_checks(:ets, checks, true),
    do: run_header_checks(Store.normalize(:ets), checks, true)

  defp run_header_checks({mod, config}, checks, true) when mod in [Store.ETS, Store.Postgres] do
    ready? = Enum.any?(checks, &(&1.id in ["store.ets", "store.postgres"] and &1.status == :ok))

    check =
      if ready? do
        result = Store.protect(fn -> mod.verify_run_headers(config) end, :save)
        run_header_result(result, mod)
      else
        row("store.run_headers", :missing, "Complete the configured Store check first.")
      end

    [check]
  end

  defp run_header_checks(_, _, true),
    do: [row("store.run_headers", :missing, "Configure the continuation Store used by the host.")]

  defp run_header_result(:ok, _),
    do: row("store.run_headers", :ok, "Keep writing continuations through the Store.")

  defp run_header_result({:error, {:store_migration_required, 4}}, Store.Postgres),
    do: missing_store_schema("store.run_headers", 4)

  defp run_header_result({:error, {:run_header_missing, %{namespace: namespace, id: id}}}, mod) do
    row("store.run_headers", :missing, run_header_rebuild_action(mod), %{
      reason: :run_header_missing,
      namespace: namespace,
      id: id
    })
  end

  defp run_header_result({:error, :run_header_missing}, mod) do
    row("store.run_headers", :missing, run_header_rebuild_action(mod), %{
      reason: :run_header_missing
    })
  end

  defp run_header_result({:error, _}, _),
    do: row("store.run_headers", :missing, "Check journal readability and the configured Store.")

  defp missing_store_schema(id, version, prefix \\ "") do
    row(
      id,
      :missing,
      prefix <> ErrorProjection.message({:store_migration_required, version}),
      ErrorProjection.store_migration_details(version)
    )
  end

  defp run_header_rebuild_action(Store.Postgres),
    do: "Run Store.Postgres.rebuild_run_headers/1 with the configured descriptor."

  defp run_header_rebuild_action(Store.ETS),
    do: "Run Store.ETS.rebuild_run_headers/1 on the owned table."

  defp recovery_checks(_, false), do: []

  defp recovery_checks(%Store.Scope{store: store}, true), do: recovery_checks(store, true)

  defp recovery_checks({Store.Postgres, config}, true) do
    check =
      case Store.protect(fn -> Store.Postgres.check_recovery_schema(config) end, :save) do
        :ok ->
          row("store.recovery", :ok, "Keep writing claims through the upgraded Store.")

        {:error, {:store_migration_required, 6}} ->
          missing_store_schema("store.recovery", 6, "Update the Store writers. ")

        {:error, {:store_migration_required, version}} when version in 1..7 ->
          missing_store_schema("store.recovery", version)

        {:error, {:invalid_lease_projection, issue}} ->
          row(
            "store.recovery",
            :missing,
            "Inspect the lease projection and its claimed root in the configured table.",
            issue
          )

        {:error, _} ->
          row("store.recovery", :missing, "Check the Store's Repo and run header schema.")
      end

    [check]
  end

  defp recovery_checks(_, true),
    do: [row("store.recovery", :missing, "Configure the PostgreSQL Store used for recovery.")]

  defp catalog_checks(_, _, false), do: []

  defp catalog_checks(store, value, true)
       when is_struct(store, Store.Scope) or is_list(store) do
    case Catalog.cast(value) do
      {:ok, catalog} -> catalog_coverage(store, catalog)
      :error -> unavailable_catalog()
    end
  end

  defp catalog_checks(_, _, true), do: unavailable_catalog()

  defp catalog_coverage(store, catalog) do
    check =
      case Continuation.census(store, include_closed: true) do
        {:ok, census} ->
          missing =
            Enum.filter(census.groups, &match?({:error, _}, Catalog.resolve(catalog, &1)))

          catalog_result(census, missing)

        {:error, :run_header_missing} ->
          row(
            "store.catalog",
            :unverified,
            "Rebuild run headers before checking catalogue coverage.",
            %{},
            false
          )

        {:error, _} ->
          row(
            "store.catalog",
            :unverified,
            "Check Store access and run header support.",
            %{},
            false
          )
      end

    [check]
  end

  defp unavailable_catalog,
    do: [
      row("store.catalog", :unverified, "Configure a scoped Store and its catalogue.", %{}, false)
    ]

  defp catalog_result(census, [_ | _] = missing) do
    row(
      "store.catalog",
      :warning,
      "Restore these exact versions or adopt settled history before retiring them.",
      %{
        open: census.open,
        closed: census.closed,
        unclassified: census.unclassified,
        missing: missing
      },
      false
    )
  end

  defp catalog_result(%{unclassified: count}, []) when count > 0 do
    row(
      "store.catalog",
      :unverified,
      "Include saved version references in the Store's run headers to verify catalogue coverage.",
      %{unclassified: count},
      false
    )
  end

  defp catalog_result(census, []),
    do:
      row(
        "store.catalog",
        :ok,
        "Retain the versions used by open records.",
        %{open: census.open},
        false
      )

  defp catalog_lock_checks(_, false), do: []

  defp catalog_lock_checks(app, true) do
    case ExAgent.Mix.CatalogLock.check(app) do
      {:ok, active} ->
        [row("catalog.lock", :ok, "Deploy with the locked definitions.", %{active: active})]

      {:error, reason} ->
        [row("catalog.lock", :missing, ExAgent.Mix.CatalogLock.action(reason))]
    end
  end

  defp mcp_lock_checks(_, false), do: []

  defp mcp_lock_checks(app, true) do
    alias ExAgent.Mix.MCPLock

    case MCPLock.check(app) do
      {:ok, count} ->
        [row("mcp.lock", :ok, "Deploy with the verified MCP declarations.", %{locks: count})]

      {:error, {reason, endpoint}} ->
        [row("mcp.lock", :missing, MCPLock.action(reason), %{endpoint: endpoint})]

      {:error, reason} ->
        [row("mcp.lock", :missing, MCPLock.action(reason))]
    end
  end

  defp jobs_checks(nil, false), do: []

  defp jobs_checks(repo, probe?) do
    check =
      cond do
        not (Code.ensure_loaded?(Jobs.Durable) and is_atom(repo) and Code.ensure_loaded?(repo) and
               function_exported?(repo, :query, 3) and
                 function_exported?(repo, :get_dynamic_repo, 0)) ->
          row(
            "jobs.durable",
            :missing,
            "Set :jobs_repo to the PostgreSQL Repo used by durable Jobs."
          )

        not probe? ->
          row(
            "jobs.durable",
            :unverified,
            "Run --check-jobs on the running host to read the Jobs schema."
          )

        not is_pid(Process.whereis(repo)) ->
          row(
            "jobs.durable",
            :missing,
            "Start the configured Jobs Repo before requesting --check-jobs."
          )

        true ->
          jobs_read(repo)
      end

    [check]
  end

  defp jobs_read(repo) do
    case apply(Jobs.Durable, :check_schema, [repo]) do
      :ok ->
        row("jobs.durable", :ok, "Retain the configured Jobs Repo and migration.")

      {:error, reason} when reason in [:missing_exagent_jobs_table, :jobs_migration_required] ->
        row(
          "jobs.durable",
          :missing,
          "Apply unified ExAgent migration 1 or restore its Jobs schema on the configured Repo's search path.",
          %{reason: reason}
        )

      _ ->
        row("jobs.durable", :missing, "Check the Jobs Repo's connectivity and read permissions.")
    end
  end

  defp quota_checks(nil, false), do: []

  defp quota_checks(repo, probe?) do
    check =
      cond do
        not (is_atom(repo) and Code.ensure_loaded?(RateLimiter.Postgres) and
               Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3)) ->
          row(
            "quota.postgres",
            :missing,
            "Set :quota_repo to the PostgreSQL Repo used for shared quota."
          )

        not probe? ->
          row(
            "quota.postgres",
            :unverified,
            "Run --check-quota on the running host to read the quota schema."
          )

        not is_pid(Process.whereis(repo)) ->
          row(
            "quota.postgres",
            :missing,
            "Start the configured quota Repo before requesting --check-quota."
          )

        true ->
          quota_read(repo)
      end

    [check]
  end

  defp quota_read(repo) do
    case apply(RateLimiter.Postgres, :check_schema, [repo]) do
      :ok ->
        row("quota.postgres", :ok, "Retain the configured quota Repo and migration.")

      {:error, {:rate_limiter_migration_required, 1}} ->
        row(
          "quota.postgres",
          :missing,
          ErrorProjection.message({:rate_limiter_migration_required, 1}),
          %{reason: :rate_limiter_migration_required, version: 1}
        )

      _ ->
        row(
          "quota.postgres",
          :missing,
          "Check the quota Repo's connectivity and read permissions."
        )
    end
  end

  defp repo_checks([], _, store) do
    if Enum.any?(store, &(&1.id == "repo.process")),
      do: [],
      else: [
        row(
          "repo.configuration",
          :unverified,
          "For SQL persistence, declare the host's :ecto_repos and Store.Postgres descriptor.",
          %{},
          false
        )
      ]
  end

  defp repo_checks(repos, running, store) when is_list(repos) do
    repos
    |> Enum.uniq()
    |> Enum.map(&repo_row(&1, running))
    |> Enum.reject(&(&1 in store))
    |> Enum.map(&%{&1 | required: false})
  end

  defp repo_checks(_, _, _),
    do: [row("repo.configuration", :missing, "Set :ecto_repos to a list of Repo modules.")]

  defp repo_row(repo, running) do
    if is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 2) do
      named("repo.process", repo, running, "Supervise the configured SQL Repo.", %{
        module: inspect(repo)
      })
    else
      row("repo.process", :missing, "Compile the configured SQL Repo and its adapter.")
    end
  end

  defp conversations(nil, _),
    do:
      row(
        "runtime.conversations",
        :unverified,
        "Set :conversations to the host's Conversations supervisor name.",
        %{},
        false
      )

  defp conversations(name, running) when is_atom(name) do
    registry = ExAgent.Conversations.registry_name(name)

    ready =
      is_pid(Process.whereis(name)) and is_pid(Process.whereis(registry)) and
        match?({:ok, _}, Registry.meta(registry, :server))

    row(
      "runtime.conversations",
      availability(ready, running),
      "Supervise ExAgent.Conversations under the configured name."
    )
  end

  defp conversations(_, _),
    do: row("runtime.conversations", :missing, "Use the local Conversations supervisor name.")

  defp runtime(kind) do
    observed = match?({:ok, [_]}, Runtime.list(kind: kind, limit: 1))

    row(
      "runtime.#{kind}",
      if(observed, do: :ok, else: :unverified),
      "Inspect ExAgent.Runtime.list(kind: :#{kind}) on the running host.",
      %{},
      false
    )
  end

  defp named(id, name, running, action, details \\ %{}),
    do: row(id, availability(is_pid(Process.whereis(name)), running), action, details)

  defp availability(true, _), do: :ok
  defp availability(false, true), do: :missing
  defp availability(false, false), do: :unverified
end
