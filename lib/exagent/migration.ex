defmodule ExAgent.Migration do
  @moduledoc stability: :stable
  @moduledoc """
  Versioned PostgreSQL schema for the bundled ExAgent adapters.

  **Stability — Stable.**

  Call from a transactional host Ecto migration. A fresh installation or
  enrollment of a 2.x schema pins version 2 on the way up and 0 on the way down.

      def up, do: ExAgent.Migration.up(version: 2)
      def down, do: ExAgent.Migration.down(version: 0)

  The version sequence is append-only. Once a version is published, its DDL
  stays fixed in both directions. Schema changes use a new version. Pin the
  version in the migration file so it can be replayed with later releases.

  Version 2 installs the shared actor checkpoint relation (`exagent_actor_checkpoints`,
  or `exagent_actor_checkpoints_2` / `exagent_actor_checkpoints_3` automatically when
  `:table` or `:memory_table` already occupies that name). On an enrolled
  version 1 database pin `up(version: 2)` and `down(version: 1)` with the
  same table options. Rollback requires an empty actor checkpoint relation.

  Version 1 installs the Store schema including the pending timer and retention
  indexes, and the Jobs, Budget, RateLimiter, Memory, ResultStore and follow-up
  relations. Oban and host application tables have their own migrations. The Repo's first
  schema on its search path owns the installation. An alternate Ecto prefix
  must match that schema.

  Set `:table` for a custom snapshots table and `:memory_table` for a custom
  Memory table. A custom snapshots table is installed alongside the default
  table used by durable Jobs. Use the same options in both directions.
  `exagent_follow_ups` is reserved for scheduled follow-ups.

  Existing 2.x schemas can be enrolled in place. After the migration commits,
  run `ExAgent.Store.Postgres.rebuild_run_headers/1` and
  `ExAgent.Store.Postgres.verify_run_headers/1` with the deployed Repo descriptor
  for each enrolled Store table with 2.x C7 journals. Complete this step before
  starting writers and Recovery. Enrollment starts at write format level 1
  for both new and existing tables.
  """

  alias ExAgent.Options
  alias ExAgent.Store.{Format, Postgres}
  alias ExAgent.Store.Postgres.Format, as: FormatState
  alias ExAgent.Store.Postgres.FollowUps
  alias ExAgent.Store.Postgres.Recovery, as: RecoverySchema
  alias ExAgent.Store.Postgres.Retention
  alias ExAgent.Memory.Postgres, as: Memory
  alias ExAgent.Jobs.Durable.Schema, as: Jobs
  alias ExAgent.RateLimiter.Postgres, as: Quota
  alias ExAgent.Tool.ResultStore.Postgres, as: ResultStore
  alias ExAgent.UsageLimits.Budget.Postgres, as: Budget

  @compile {:no_warn_undefined, [Ecto.Migration, Budget, Quota, ResultStore]}
  @version 2
  @snapshots "exagent_snapshots"
  @memory "exagent_memory"
  @ledger "exagent_schema_migrations"
  @checkpoints "exagent_actor_checkpoints"
  @shared ~w(exagent_jobs exagent_quota_cooldowns exagent_quota_attempts
    exagent_spend_budget_thresholds exagent_spend_budget_reservations
    exagent_spend_budget_accounts exagent_tool_results) ++ [FollowUps.table()]

  @doc "The latest unified schema version in this release."
  @spec current_version() :: pos_integer()
  def current_version, do: @version

  @doc "Install up to the target `:version`, inclusive. Defaults to the latest version."
  @spec up(keyword()) :: :ok
  def up(opts \\ []), do: schedule(:up, opts, @version)

  @doc """
  Roll back to the target `:version`, which defaults to 0. Stop writers and
  settle or cancel scheduled follow-ups and open timers in every enrolled Store
  first. Version 0 removes enrollment and empty tables created by the unified
  migration, plus the pending timer and retention indexes on adopted Stores.
  Adopted tables and their other additive schema repairs are preserved. Rollback refuses to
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
  def layout!(table, memory_table) do
    Postgres.validate_config!({__MODULE__, table: table})
    Memory.schema_sql(memory_table)
    new_names = store_tables(table) ++ [memory_table, sequence(memory_table)]

    if Enum.uniq(new_names) != new_names or
         Enum.any?(new_names, &(&1 in [@ledger | @shared])),
       do: raise(ArgumentError, "ExAgent migration table names collide")

    {table, memory_table}
  end

  @doc false
  @spec actor_checkpoint_table(String.t(), String.t()) :: String.t()
  def actor_checkpoint_table(table, memory) do
    cond do
      @checkpoints not in [table, memory] -> @checkpoints
      (@checkpoints <> "_2") not in [table, memory] -> @checkpoints <> "_2"
      true -> @checkpoints <> "_3"
    end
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
    {table, memory} = layout!(opts[:table], opts[:memory_table])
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

  defp migrate(repo, nil, :up, target, table, memory) when target in 1..2 do
    enroll(repo, table, memory)
    if target == 2, do: install_actor_checkpoints(repo, table, memory)
  end

  defp migrate(repo, %{version: 1, table: table, memory: memory}, :up, 2, _, _),
    do: install_actor_checkpoints(repo, table, memory)

  defp migrate(repo, %{version: 2, table: table, memory: memory} = state, :down, target, _, _)
       when target < 2 do
    checkpoints = actor_checkpoint_table(table, memory)
    lock!(repo, checkpoints)
    assert_empty!(repo, checkpoints)
    query!(repo, "DROP TABLE #{quote_name(checkpoints)}")
    query!(repo, "UPDATE #{@ledger} SET version = 1 WHERE singleton")
    if target == 0, do: unenroll(repo, state)
  end

  defp migrate(repo, state, :down, 0, _table, _memory) when not is_nil(state),
    do: unenroll(repo, state)

  defp migrate(_, _, _, _, _, _), do: :ok

  defp install_actor_checkpoints(repo, table, memory) do
    checkpoints = actor_checkpoint_table(table, memory)

    if relation_exists?(repo, checkpoints),
      do: raise(ArgumentError, "the actor checkpoint table name is already in use")

    query!(repo, """
    CREATE TABLE #{quote_name(checkpoints)} (
      store_table text NOT NULL,
      key bytea NOT NULL CHECK (octet_length(key) = 32),
      revision bigint NOT NULL CHECK (revision > 0),
      writer bytea NOT NULL CHECK (octet_length(writer) = 16),
      data bytea NOT NULL,
      PRIMARY KEY (store_table, key)
    )
    """)

    query!(repo, "UPDATE #{@ledger} SET version = 2 WHERE singleton")
  end

  defp enroll(repo, table, memory) do
    stores = store_tables(table)
    relations = stores ++ [memory, sequence(memory) | @shared]
    created = Enum.reject(relations, &relation_exists?(repo, &1))

    unless FollowUps.table() in created,
      do: raise(ArgumentError, "the scheduled follow-up table name is already in use")

    levels =
      Map.new(stores, fn name ->
        Enum.each(1..7, fn version ->
          statements!(repo, Postgres.migration_sql(:up, version: version, table: name))
        end)

        statements!(repo, Retention.migration_sql(:up, quote_name(name)))
        level = Format.initial()
        :ok = result!(FormatState.initialize(repo, quote_name(name), level))
        {name, level}
      end)

    statements!(repo, [Jobs.migration_sql()])
    statements!(repo, Budget.migration_sql(:up))
    statements!(repo, Quota.migration_sql(:up, version: 1))
    statements!(repo, Memory.schema_sql(memory))
    statements!(repo, ResultStore.migration_sql(:up, version: 1))
    statements!(repo, FollowUps.migration_sql())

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
    follow_ups = FollowUps.table()
    lock!(repo, follow_ups)
    assert_empty!(repo, follow_ups)

    for name <- store_tables(table) do
      lock!(repo, name)
      check_open_timers!(repo, name)
      :ok = result!(FormatState.remove(repo, quote_name(name), Map.fetch!(levels, name)))
      statements!(repo, Retention.migration_sql(:down, quote_name(name)))
      statements!(repo, Postgres.migration_sql(:down, version: 7, table: name))

      if name in created do
        assert_empty!(repo, name)
        statements!(repo, Postgres.migration_sql(:down, version: 6, table: name))
        statements!(repo, Postgres.migration_sql(:down, version: 2, table: name))
        statements!(repo, Postgres.migration_sql(:down, version: 1, table: name))
      end
    end

    for name <- [memory | @shared], name in created and name != follow_ups do
      lock!(repo, name)
      assert_empty!(repo, name)
      query!(repo, "DROP TABLE #{quote_name(name)}")
    end

    query!(repo, "DROP TABLE #{quote_name(follow_ups)}")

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
          if version == 1 and FollowUps.table() not in created,
            do:
              raise(
                ArgumentError,
                "recreate the unified schema installed by a 3.0 development build"
              )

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

  defp check_open_timers!(repo, name) do
    case RecoverySchema.open_timers?(repo, quote_name(name)) do
      {:ok, false} ->
        :ok

      {:ok, true} ->
        raise ArgumentError, "cannot remove the timer index with open timers in #{name}"

      {:error, error} ->
        raise error
    end
  end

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
