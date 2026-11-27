defmodule ExAgent.Migration do
  @moduledoc stability: :stable
  @moduledoc """
  Versioned PostgreSQL schema for the bundled ExAgent adapters.

  **Stability — Stable.**

  Call from a transactional host Ecto migration. An upgrade from unified
  version 2 to 3 pins both versions.

      def up, do: ExAgent.Migration.up(version: 3)
      def down, do: ExAgent.Migration.down(version: 2)

  The version sequence is append-only. Once a version is published, its DDL
  stays fixed in both directions. Schema changes use a new version. Pin the
  version in the migration file so it can be replayed with later releases.

  Version 1 includes the Store's historical SQL 1–6 and the Jobs, Budget,
  RateLimiter, Memory and ResultStore relations. Version 2 adds Budget receipt
  labels and threshold claims. Version 3 indexes pending timers in each
  enrolled Store. Version 4 stores scheduled conversation follow-ups.
  Oban and host application tables have their own
  migrations. The Repo's first schema on its search
  path owns the installation. An alternate Ecto prefix must match that schema.

  Set `:table` for a custom snapshots table and `:memory_table` for a custom
  Memory table. A custom snapshots table is installed alongside the default
  table used by durable Jobs. Use the same options in both directions.
  Starting in version 4, `exagent_follow_ups` is reserved for scheduled follow-ups.

  Existing ExAgent schemas can be enrolled in place. If SQL 6 reports a
  missing lease projection, backfill it with
  `ExAgent.Store.Postgres.rebuild_run_headers/1` using the deployed descriptor
  and retry. Enrollment starts at write format level 1 for both new and
  existing tables.
  """

  alias ExAgent.Options
  alias ExAgent.Store.{Format, Postgres}
  alias ExAgent.Store.Postgres.Format, as: FormatState
  alias ExAgent.Store.Postgres.FollowUps
  alias ExAgent.Store.Postgres.Recovery, as: RecoverySchema
  alias ExAgent.Memory.Postgres, as: Memory
  alias ExAgent.Jobs.Durable.Schema, as: Jobs
  alias ExAgent.RateLimiter.Postgres, as: Quota
  alias ExAgent.Tool.ResultStore.Postgres, as: ResultStore
  alias ExAgent.UsageLimits.Budget.Postgres, as: Budget

  @compile {:no_warn_undefined, [Ecto.Migration, Budget, Quota, ResultStore]}
  @version 4
  @snapshots "exagent_snapshots"
  @memory "exagent_memory"
  @ledger "exagent_schema_migrations"
  @budget_thresholds "exagent_spend_budget_thresholds"
  @shared ~w(exagent_jobs exagent_quota_cooldowns exagent_quota_attempts
    exagent_spend_budget_reservations exagent_spend_budget_accounts exagent_tool_results)

  @doc "The latest unified schema version in this release."
  @spec current_version() :: pos_integer()
  def current_version, do: @version

  @doc "Install up to the target `:version`, inclusive. Defaults to the latest version."
  @spec up(keyword()) :: :ok
  def up(opts \\ []), do: schedule(:up, opts, @version)

  @doc """
  Roll back to the target `:version`, which defaults to 0. Version 4 can be removed
  after pending follow-ups have been delivered or cancelled. Rolling back version 3 requires
  settling or cancelling open timers in every enrolled Store table.
  Stop the timer writers before draining the waits and dropping the index.
  Rolling back version 2 drops Budget attribution and threshold claims while
  preserving spend receipts. Switch every PostgreSQL Budget process to a
  binary compatible with v1 before removing v2. The 3.0 Budget writer
  requires v2 even for reservations without labels. Version 0
  removes enrollment and empty tables created by the unified migration. It
  preserves adopted tables and their additive schema repairs. It refuses to
  undo a finalized format level.
  """
  @spec down(keyword()) :: :ok
  def down(opts \\ []), do: schedule(:down, opts, 0)

  @doc """
  Read the applied unified schema version on the Repo's search path.
  Returns 0 for a fresh or legacy schema. Pass `:repo` outside an Ecto
  migration and optionally `:table` to check a specific Store.
  """
  @spec migrated_version(keyword()) :: non_neg_integer()
  def migrated_version(opts \\ []) do
    opts = Options.validate!(opts, "Migration.migrated_version", [:repo, :table])
    repo = Keyword.get_lazy(opts, :repo, &migration_repo!/0)

    case installed(repo) do
      nil ->
        0

      %{version: version, table: primary} ->
        unless is_nil(opts[:table]) or opts[:table] in store_tables(primary),
          do: raise(ArgumentError, "the unified schema is enrolled for a different Store table")

        version
    end
  end

  @doc false
  def layout!(table, memory_table), do: layout!(table, memory_table, @version)

  defp layout!(table, memory_table, version) do
    Postgres.validate_config!({__MODULE__, table: table})
    Memory.schema_sql(memory_table)
    new_names = store_tables(table) ++ [memory_table, sequence(memory_table)]

    # Pinned migrations from before version 4 can replay an existing host layout.
    if Enum.uniq(new_names) != new_names or
         Enum.any?(new_names, &(&1 in [@ledger, @budget_thresholds | @shared])) or
         (version >= 4 and FollowUps.table() in new_names),
       do: raise(ArgumentError, "ExAgent migration table names collide")

    {table, memory_table}
  end

  defp schedule(direction, opts, default) do
    opts =
      Options.validate!(opts, "Migration",
        version: default,
        table: @snapshots,
        memory_table: @memory
      )

    target = opts[:version]
    Options.check!(target in 0..@version, "Migration", :version, "a supported schema version")
    {table, memory} = layout!(opts[:table], opts[:memory_table], target)
    migration = ecto_migration!()

    migration.execute(fn ->
      repo = migration.repo()

      unless repo.in_transaction?(),
        do: raise(ArgumentError, "ExAgent migrations require a transactional Ecto migration")

      %{rows: [[schema]]} = query!(repo, "SELECT current_schema()")
      prefix = migration.prefix()

      unless not is_nil(schema) and (is_nil(prefix) or to_string(prefix) == schema),
        do: raise(ArgumentError, "ExAgent migrations use the Repo's first search path schema")

      # Serializes enrollment even when Ecto migrations use separate version
      # tables in the same database.
      query!(repo, "SELECT pg_advisory_xact_lock(822032, 3100)")
      migrate(repo, installed(repo), direction, target, table, memory)
    end)

    :ok
  end

  defp migration_repo! do
    migration = ecto_migration!()
    migration.repo()
  end

  defp ecto_migration! do
    unless Code.ensure_loaded?(Ecto.Migration),
      do: raise(ArgumentError, "ExAgent.Migration requires ecto_sql and a PostgreSQL Repo")

    Ecto.Migration
  end

  defp migrate(_repo, %{version: version}, _, _, _, _) when version > @version,
    do: raise(ArgumentError, "the unified schema requires a newer ExAgent release")

  defp migrate(_, %{table: enrolled, memory: enrolled_memory}, _, _, table, memory)
       when enrolled != table or enrolled_memory != memory,
       do: raise(ArgumentError, "the unified schema uses different table options")

  defp migrate(repo, nil, :up, target, table, memory) when target >= 1 do
    enroll(repo, table, memory)
    migrate(repo, %{version: 1}, :up, target, table, memory)
  end

  defp migrate(repo, %{version: version}, :up, target, table, _) when version < target do
    for step <- (version + 1)..target, do: apply_version!(repo, :up, step, table)
    :ok
  end

  defp migrate(repo, %{version: version} = state, :down, target, table, memory)
       when version > 1 and version > target do
    apply_version!(repo, :down, version, table)
    migrate(repo, %{state | version: version - 1}, :down, target, table, memory)
  end

  defp migrate(repo, state, :down, 0, _table, _memory) when not is_nil(state),
    do: unenroll(repo, state)

  defp migrate(_, _, _, _, _, _), do: :ok

  defp apply_version!(repo, direction, step, table) do
    check_version_change!(repo, direction, step, table)
    statements!(repo, version_sql(direction, step, table))
    applied = if direction == :up, do: step, else: step - 1
    query!(repo, "UPDATE #{@ledger} SET version = $1 WHERE singleton", [applied])
  end

  defp check_version_change!(repo, :down, 3, table) do
    for name <- store_tables(table) do
      lock!(repo, name)

      case RecoverySchema.open_timers?(repo, quote_name(name)) do
        {:ok, false} ->
          :ok

        {:ok, true} ->
          raise ArgumentError, "cannot remove the timer index with open timers in #{name}"

        {:error, error} ->
          raise error
      end
    end
  end

  defp check_version_change!(repo, :down, 4, _) do
    table = FollowUps.table()
    lock!(repo, table)
    assert_empty!(repo, table)
  end

  defp check_version_change!(repo, :up, 4, _) do
    if relation_exists?(repo, FollowUps.table()),
      do: raise(ArgumentError, "the scheduled follow-up table name is already in use")
  end

  defp check_version_change!(_, _, _, _), do: :ok

  defp version_sql(:up, 2, _table) do
    [
      "ALTER TABLE exagent_spend_budget_reservations ADD COLUMN labels jsonb",
      """
      CREATE TABLE #{@budget_thresholds} (
        scope bytea NOT NULL REFERENCES exagent_spend_budget_accounts (scope),
        window_start bigint NOT NULL,
        threshold smallint NOT NULL CHECK (threshold BETWEEN 1 AND 100),
        PRIMARY KEY (scope, window_start, threshold)
      )
      """
    ]
  end

  defp version_sql(:down, 2, _table) do
    [
      "DROP TABLE #{@budget_thresholds}",
      "ALTER TABLE exagent_spend_budget_reservations DROP COLUMN labels"
    ]
  end

  defp version_sql(direction, 3, table) do
    for name <- store_tables(table),
        sql <- Postgres.migration_sql(direction, version: 7, table: name),
        do: sql
  end

  defp version_sql(:up, 4, _table), do: FollowUps.migration_sql()
  defp version_sql(:down, 4, _table), do: ["DROP TABLE #{FollowUps.table()}"]

  defp enroll(repo, table, memory) do
    stores = store_tables(table)
    relations = stores ++ [memory, sequence(memory) | @shared]
    created = Enum.reject(relations, &relation_exists?(repo, &1))

    levels =
      Map.new(stores, fn name ->
        Enum.each(1..6, fn version ->
          statements!(repo, Postgres.migration_sql(:up, version: version, table: name))
        end)

        level = Format.initial()
        :ok = result!(FormatState.initialize(repo, quote_name(name), level))
        {name, level}
      end)

    statements!(repo, [Jobs.migration_sql()])
    statements!(repo, Budget.migration_sql(:up))
    statements!(repo, Quota.migration_sql(:up, version: 1))
    statements!(repo, Memory.schema_sql(memory))
    statements!(repo, ResultStore.migration_sql(:up, version: 1))

    query!(repo, """
    CREATE TABLE IF NOT EXISTS #{@ledger} (
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      version integer NOT NULL CHECK (version > 0),
      snapshot_table text NOT NULL,
      memory_table text NOT NULL,
      created_objects text[] NOT NULL,
      store_levels text NOT NULL
    )
    """)

    query!(
      repo,
      "INSERT INTO #{@ledger} (version, snapshot_table, memory_table, created_objects, store_levels) " <>
        "VALUES ($1, $2, $3, $4, $5)",
      [1, table, memory, created, Jason.encode!(levels)]
    )
  end

  defp unenroll(repo, %{table: table, memory: memory, created: created, levels: levels}) do
    for name <- store_tables(table) do
      lock!(repo, name)
      :ok = result!(FormatState.remove(repo, quote_name(name), Map.fetch!(levels, name)))

      if name in created do
        assert_empty!(repo, name)
        statements!(repo, Postgres.migration_sql(:down, version: 6, table: name))
        statements!(repo, Postgres.migration_sql(:down, version: 2, table: name))
        statements!(repo, Postgres.migration_sql(:down, version: 1, table: name))
      end
    end

    for name <- [memory | @shared], name in created do
      lock!(repo, name)
      assert_empty!(repo, name)
      query!(repo, "DROP TABLE #{quote_name(name)}")
    end

    if sequence(memory) in created,
      do: query!(repo, "DROP SEQUENCE #{quote_name(sequence(memory))}")

    query!(repo, "DROP TABLE #{@ledger}")
  end

  defp installed(repo) do
    if relation_exists?(repo, @ledger) do
      case query!(repo, """
           SELECT version, snapshot_table, memory_table, created_objects, store_levels
           FROM #{@ledger} WHERE singleton
           """).rows do
        [[version, table, memory, created, levels]] ->
          %{
            version: version,
            table: table,
            memory: memory,
            created: created,
            levels: Jason.decode!(levels)
          }

        [] ->
          nil
      end
    end
  end

  defp relation_exists?(repo, name) do
    case query!(
           repo,
           """
           SELECT pg_catalog.to_regclass($1)::oid,
                  pg_catalog.to_regclass(pg_catalog.quote_ident(current_schema()) || '.' || $1)::oid
           """,
           [quote_name(name)]
         ).rows do
      [[nil, nil]] -> false
      [[oid, oid]] -> true
      _ -> raise ArgumentError, "an ExAgent relation resolves outside the Repo's first schema"
    end
  end

  defp store_tables(table), do: Enum.uniq([table, @snapshots])
  defp sequence(memory), do: memory <> "_version_seq"

  defp lock!(repo, table),
    do: query!(repo, "LOCK TABLE #{quote_name(table)} IN ACCESS EXCLUSIVE MODE")

  defp assert_empty!(repo, table) do
    unless query!(repo, "SELECT 1 FROM #{quote_name(table)} LIMIT 1").rows == [],
      do: raise(ArgumentError, "cannot roll back ExAgent schema while #{table} holds data")
  end

  defp quote_name(name), do: ~s("#{name}")
  defp statements!(repo, statements), do: Enum.each(statements, &query!(repo, &1))

  defp query!(repo, sql, params \\ []),
    do: repo.query!(sql, params, log: false, telemetry_event: nil, timeout: :infinity)

  defp result!({:ok, _}), do: :ok
  defp result!({:error, %{__exception__: true} = error}), do: raise(error)

  defp result!({:error, reason}),
    do: raise("ExAgent format metadata could not be changed (#{reason})")
end
