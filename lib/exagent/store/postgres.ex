defmodule ExAgent.Store.Postgres do
  @moduledoc stability: :stable
  @moduledoc """
  A durable `ExAgent.Store` backed by PostgreSQL, for resume across crashes and
  multiple nodes.

  **Stability — Stable.**

  Snapshots are stored as **JSON** (the same strict serialization `ExAgent.Store.ETS`
  uses), never raw Erlang terms — so nothing non-serializable (pids,
  closures) can land in the database. The store is **DB-free by default** in the
  rest of exAgent: this module needs `ecto_sql` + `postgrex`, declared as optional
  dependencies that a host app adds when it wants a durable store.
  JSON does not redact secrets present in application data. Ordinary snapshots
  retain their single-writer contract. Continuation commands use one row
  transaction and receipts; they do not make external effects transactional.
  Real SQL recovery/locking qualification is separate from offline protocol tests.

  ## Wiring

  The store takes the host app's `Ecto.Repo` as its config (the host owns the
  database connection — exAgent never does):

      # 1) add deps in your app:
      #   {:ecto_sql, "~> 3.0"}, {:postgrex, "~> 0.19"}
      # 2) in a transactional Ecto migration:
      #   def up, do: ExAgent.Migration.up(version: 1)
      #   def down, do: ExAgent.Migration.down(version: 0)
      # 3) use it:
      ExAgent.AgentSupervisor.start_agent(
        agent: agent_template,
        agent_id: "dm",
        store: {ExAgent.Store.Postgres, MyApp.Repo}
      )

  The snapshots table is `exagent_snapshots` by default; override it with
  `{ExAgent.Store.Postgres, {MyApp.Repo, table: "my_snapshots"}}`.

  Both Store configurations read inline and fragmented rows. After installing
  the unified migration, use
  `{MyApp.Repo, segments: true}` to write large records and snapshots as
  immutable fragments.
  Server and Session validate descriptor options before starting.

  Unified migration 1 includes Store SQL 4 for continuation transitions and
  run pages. If the header column or its index is missing, they return
  `{:error, {:store_migration_required, 4}}`. Rebuild the derived headers on
  existing tables with `rebuild_run_headers/1`.

  Unified migration 2 installs the actor checkpoint relation in the first
  schema on the Repo's search path. Actor claims and saves compare the
  expected revision and writer token on the primary row.

  Durable turn admission requires SQL migration 5. It indexes one row per
  receipt, with the expiry watermark and receipt committed together.

  The supervised recovery sweep requires SQL migration 6. The index uses
  effective claim horizons and headers for uncertain and ready records.
  Run `check_recovery_schema/1` after upgrading writers and migrating an
  existing table.

  Supervise `ExAgent.Store.Postgres.Maintenance` after the Repo to reclaim
  expired tombstones and retired records. It uses the retention indexes
  installed by the unified migration.

  ## Why not own the database?

  A library shouldn't own your connection pool, credentials or migrations. The
  repo comes from your app; exAgent only issues parameterized SQL against one
  table.
  """

  @behaviour ExAgent.Store

  alias ExAgent.Server.{Admission, Fork, Snapshot}
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Continuation.{Deferral, Lease, Record, RunHeader, Storage, Transition}
  alias ExAgent.Retention.{Forks, Subject}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.FollowUps
  alias ExAgent.Store.Postgres.{Admissions, Leases, Retention, Segments}
  alias ExAgent.Store.Postgres.FollowUps, as: Scheduled
  alias ExAgent.Store.Postgres.Format, as: FormatState
  alias ExAgent.Store.Postgres.Recovery, as: RecoveryScan

  @default_table "exagent_snapshots"
  @transaction_timeout_ms 5_000
  @renewal_lock_timeout_ms 4_000
  @clock_sql "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"
  @run_header_schema """
  EXISTS (
    SELECT 1 FROM pg_catalog.pg_attribute
    WHERE attrelid = $1::text::regclass AND attname = 'continuation_header' AND NOT attisdropped
  ) AND EXISTS (
    SELECT 1 FROM pg_catalog.pg_index AS i
    JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
    WHERE i.indrelid = $1::text::regclass AND idx.relname = $2 AND i.indisvalid AND i.indisready
  )
  """

  defp private_query(repo, sql, params) do
    repo.query(sql, params, log: false, telemetry_event: nil)
  end

  defp conf(repo) when is_atom(repo), do: conf({repo, []})

  defp conf({repo, opts}) when is_atom(repo) and repo not in [nil, true, false] do
    opts =
      ExAgent.Options.validate!(opts, "Store.Postgres", table: @default_table, segments: false)

    ExAgent.Options.check!(is_boolean(opts[:segments]), "Store.Postgres", :segments, "a boolean")
    {repo, identifier!(opts[:table]), opts[:segments]}
  end

  defp conf(_),
    do: raise(ArgumentError, "expected Repo or {Repo, options} for Store.Postgres")

  defp identifier!(name) when is_binary(name) do
    if Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,62}\z/, name),
      do: ~s("#{name}"),
      else: raise(ArgumentError, "invalid Store table identifier")
  end

  defp identifier!(_), do: raise(ArgumentError, "invalid Store table identifier")

  @doc false
  def validate_config!(config) do
    {_, _, segments?} = conf(config)
    if segments?, do: :segments, else: :inline
  end

  @doc false
  def same_storage?(a, b) do
    {repo, table, _} = conf(a)
    match?({^repo, ^table, _}, conf(b))
  end

  @impl true
  @doc false
  def format_level(config) do
    {repo, table, _} = conf(config)
    FormatState.level(repo, table)
  end

  @impl true
  @doc false
  def load_actor_checkpoint(config, key) do
    {repo, table, _} = conf(config)

    with {:ok, relation} <- checkpoint_relation(repo) do
      sql = "SELECT revision, writer, data FROM #{relation} WHERE store_table = $1 AND key = $2"

      case private_query(repo, sql, [table, key]) do
        {:ok, %{rows: [[rev, writer, data]]}} -> {:ok, rev, writer, data}
        {:ok, %{rows: []}} -> :not_found
        error -> checkpoint_error(error)
      end
    end
  end

  @impl true
  @doc false
  def cas_actor_checkpoint(config, key, expected, writer, body) do
    {repo, table, _} = conf(config)

    if repo.in_transaction?() do
      {:error, {:unsupported, :transactional_delivery}}
    else
      with {:ok, relation} <- checkpoint_relation(repo) do
        case checkpoint_cas(repo, relation, [table, key, writer], expected, body) do
          {:ok, %{num_rows: 1}} -> :ok
          {:ok, %{num_rows: 0}} -> {:error, :conflict}
          error -> checkpoint_error(error)
        end
      end
    end
  end

  # Migration enrolls the first schema. A missing v2 relation must never fall
  # through to a different tenant further along the Repo's search path.
  defp checkpoint_relation(repo) do
    sql = """
    SELECT pg_catalog.quote_ident(pg_catalog.current_schema()),
           pg_catalog.to_regclass(pg_catalog.quote_ident(pg_catalog.current_schema()) || '.exagent_schema_migrations') IS NOT NULL
    """

    with {:ok, %{rows: [[schema, true]]}} when is_binary(schema) <- private_query(repo, sql, []),
         {:ok, %{rows: [[version, snap, mem]]}} when is_integer(version) and version >= 2 <-
           private_query(
             repo,
             "SELECT version, snapshot_table, memory_table FROM #{schema}.exagent_schema_migrations WHERE singleton",
             []
           ) do
      {:ok, schema <> "." <> ExAgent.Migration.actor_checkpoint_table(snap, mem)}
    else
      {:ok, %{rows: [[schema, false]]}} when is_binary(schema) ->
        {:error, {:unified_migration_required, 2}}

      {:ok, %{rows: []}} ->
        {:error, {:unified_migration_required, 2}}

      {:ok, %{rows: [[version, _, _]]}} when is_integer(version) and version < 2 ->
        {:error, {:unified_migration_required, 2}}

      {:error, _} = error ->
        checkpoint_error(error)

      _ ->
        {:error, :checkpoint_store_failed}
    end
  end

  defp checkpoint_cas(repo, relation, key, :absent, body) when is_binary(body) do
    private_query(
      repo,
      """
      INSERT INTO #{relation} (store_table, key, writer, revision, data)
      VALUES ($1, $2, $3, 1, $4) ON CONFLICT (store_table, key) DO NOTHING
      """,
      key ++ [body]
    )
  end

  defp checkpoint_cas(repo, relation, key, {rev, token}, body) do
    {assignment, data} = if body == :claim, do: {"", []}, else: {", data = $6", [body]}

    private_query(
      repo,
      """
      UPDATE #{relation} SET revision = revision + 1, writer = $3#{assignment}
      WHERE store_table = $1 AND key = $2 AND revision = $4 AND writer = $5
      """,
      key ++ [rev, token] ++ data
    )
  end

  defp checkpoint_error({:error, %{postgres: %{code: :undefined_table}}}),
    do: {:error, {:unified_migration_required, 2}}

  defp checkpoint_error(_), do: {:error, :checkpoint_store_failed}

  @impl true
  @doc false
  def finalize_format(config, change) do
    {repo, table, _} = conf(config)

    if repo.in_transaction?() do
      {:error, {:unsupported, :transactional_delivery}}
    else
      transaction(repo, fn -> FormatState.finalize(repo, table, change) end)
    end
  end

  # ----- agents -------------------------------------------------------------
  @impl true
  def save_agent_snapshot(config, %Snapshot{} = snap) do
    with {:ok, binary} <- Storage.encode_snapshot(snap),
         do: save_snapshot(conf(config), :agent, snap.agent_id, snap.revision, binary)
  end

  @impl true
  def load_agent_snapshot(config, agent_id) do
    with {:ok, bytes} <- load_document(conf(config), agent_key(agent_id)),
         do: Storage.snapshot(bytes, :agent, agent_id)
  end

  @impl true
  def list_agent_snapshots(config), do: list_agent_snapshots(config, :all)

  @doc false
  def list_agent_snapshots(config, namespace) do
    {_, table, _} = db = conf(config)
    {predicate, params} = inventory_filter(namespace)

    sql = fn segments? ->
      {source, cols} = document_projection(table, segments?)
      "SELECT key, #{Enum.join(cols, ", ")} FROM #{source} WHERE " <> predicate
    end

    ExAgent.Store.protect(
      fn ->
        with {:ok, %{rows: rows}} <- query_documents(db, sql, params, 1) do
          ExAgent.Store.Inventory.collect(rows, fn
            ["agent:" <> key | fields] ->
              with {:ok, bytes} <- decode_document(fields),
                   do: ExAgent.Store.Inventory.decode(key, bytes, namespace)

            _ ->
              {:error, :invalid_snapshot}
          end)
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_store_return}
        end
      end,
      :load
    )
  end

  defp document_projection(table, false), do: {table, ["data"]}

  defp document_projection(table, true),
    do: {"#{table} AS root", Segments.fields(table, "root")}

  # Legacy SQL 1–6 installations may omit the segment columns. On an
  # inline descriptor, retry an entire read with the segmented projection
  # if it finds a manifest. The result uses a single MVCC snapshot.
  defp query_documents({repo, _, true}, sql, params, _),
    do: private_query(repo, sql.(true), params)

  defp query_documents({repo, _, false}, sql, params, data_index) do
    with {:ok, %{rows: rows}} = result <- private_query(repo, sql.(false), params) do
      if Enum.any?(rows, &Segments.manifest?(Enum.at(&1, data_index))),
        do: private_query(repo, sql.(true), params),
        else: result
    end
  end

  defp decode_document([bytes]) do
    case Segments.inline(bytes) do
      :segmented -> {:error, :invalid_record}
      result -> result
    end
  end

  defp decode_document(fields), do: Segments.decode(fields)

  defp inventory_filter(:all), do: {"key LIKE 'agent:%'", []}

  defp inventory_filter(nil) do
    prefix = Storage.physical({:agent, RuntimeIdentity.reserved_prefix()})
    {~s|key LIKE 'agent:%' AND left(key, length($1)) COLLATE "C" <> $1|, [prefix]}
  end

  defp inventory_filter(namespace) do
    prefix = Storage.physical({:agent, RuntimeIdentity.namespace_prefix(namespace)})
    {~s|left(key, length($1)) COLLATE "C" = $1|, [prefix]}
  end

  @impl true
  def list_agent_headers(config, namespace, after_key, count) when count in 1..101 do
    {repo, table, _} = conf(config)
    prefix = agent_key(RuntimeIdentity.namespace_prefix(namespace) || "")
    {op, lower} = keyset_start(prefix, if(after_key, do: agent_key(after_key)))

    {sql, params} = header_query(table, namespace, op, lower, prefix_upper(prefix), count)

    with {:ok, %{rows: rows}} <- private_query(repo, sql, params) do
      ExAgent.Store.Inventory.collect(rows, fn
        ["agent:" <> key, revision, %DateTime{} = date] when is_binary(revision) ->
          case Integer.parse(revision) do
            {n, ""} when n >= 0 -> {:ok, %{agent_id: key, revision: n, updated_at: date}}
            _ -> {:error, :invalid_snapshot}
          end

        _ ->
          {:error, :invalid_store_return}
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp keyset_start(prefix, after_key) when is_nil(after_key) or after_key < prefix,
    do: {">=", prefix}

  defp keyset_start(_prefix, after_key), do: {">", after_key}

  defp header_query(table, nil, op, lower, upper, count) do
    reserved = agent_key(RuntimeIdentity.reserved_prefix())

    # Two disjoint index ranges skip the entire reserved namespace prefix.
    # Bound each input so the final merge never accumulates a whole range.
    before_scope = header_scan(table, op, "$4")
    after_scope = header_scan(table, op, "$2", ~s|AND key COLLATE "C" >= $5|)

    sql = """
    SELECT key, snapshot_revision, updated_at
    FROM ((#{before_scope}) UNION ALL (#{after_scope})) AS headers
    ORDER BY key COLLATE "C" LIMIT $3
    """

    {sql, [lower, upper, count, reserved, prefix_upper(reserved)]}
  end

  defp header_query(table, _namespace, op, lower, upper, count),
    do: {header_scan(table, op, "$2"), [lower, upper, count]}

  defp header_scan(table, op, upper, filter \\ "") do
    """
    SELECT key, snapshot_revision, updated_at FROM #{table}
    WHERE snapshot_revision IS NOT NULL AND key COLLATE "C" #{op} $1
      AND key COLLATE "C" < #{upper} #{filter}
    ORDER BY key COLLATE "C" LIMIT $3
    """
  end

  # The physical prefix is ASCII. Its byte successor bounds the whole range
  # under C collation, including encoded namespaces with LIKE metacharacters.
  defp prefix_upper(prefix),
    do: binary_part(prefix, 0, byte_size(prefix) - 1) <> <<:binary.last(prefix) + 1>>

  @impl true
  def delete_agent_snapshot(config, agent_id) do
    delete_legacy(conf(config), agent_key(agent_id))
  end

  # ----- sessions -----------------------------------------------------------
  @impl true
  def save_session_snapshot(config, %SessionSnapshot{} = snap) do
    with {:ok, binary} <- Storage.encode_snapshot(snap),
         do: save_snapshot(conf(config), :session, snap.session_id, snap.revision, binary)
  end

  @impl true
  def load_session_snapshot(config, session_id) do
    with {:ok, bytes} <- load_document(conf(config), session_key(session_id)),
         do: Storage.snapshot(bytes, :session, session_id)
  end

  @impl true
  def delete_session_snapshot(config, session_id) do
    delete_legacy(conf(config), session_key(session_id))
  end

  # ----- schema -------------------------------------------------------------
  @doc false
  @spec snapshot_schema_readable?(module() | {module(), keyword()}) :: boolean()
  def snapshot_schema_readable?(config) do
    {repo, table, segments?} = conf(config)
    sql = "SELECT key, data, updated_at, snapshot_revision FROM #{table} LIMIT 0"

    match?({:ok, %{rows: []}}, private_query(repo, sql, [])) and
      (not segments? or Segments.schema_readable?(repo, table))
  end

  @doc false
  @spec check_run_header_schema(module() | {module(), keyword()}) :: :ok | {:error, term()}
  def check_run_header_schema(config), do: require_run_header_schema(conf(config))

  @doc false
  def check_admission_schema(config) do
    {repo, table, _} = conf(config)
    Admissions.check_schema(repo, table)
  end

  @doc false
  def check_retention_schema(config), do: config |> conf() |> Retention.check_schema()

  @doc deprecated: "Use ExAgent.Migration for new migrations. Removal in 4.0."
  @doc """
  Replay a historical host migration using Store SQL 1, 2, 4, 5 and 6.
  Retained through 3.x for 2.x host migration files.

  Apply `ExAgent.Migration` for a fresh installation or to finish a 2.x upgrade.
  The unified migration installs the complete 3.0 schema, including fragments
  (Store SQL 3) and the timer index (Store SQL 7). Backfill existing journals
  with `rebuild_run_headers/1` as described by `ExAgent.Migration`.

  When replaying this helper, use Ecto migration locking. Concurrent first
  creation can return `unique_violation` and a repeat after commit is safe.
  """
  @spec migrate(module(), String.t()) :: :ok | {:error, term()}
  def migrate(repo, table \\ @default_table) do
    statements =
      for v <- [1, 2, 4, 5, 6], sql <- migration_sql(:up, version: v, table: table), do: sql

    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case repo.query(sql, []) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc deprecated: "Use ExAgent.Migration for new migrations. Removal in 4.0."
  @doc candidate_variants: [:timer_recovery_index]
  @doc """
  PostgreSQL statements retained for host migrations written against the
  per-Store SQL sequence. Use `ExAgent.Migration` for new migrations.
  Version 1 creates the snapshots table. Its rollback deletes that table and its contents.
  Version 2 adds a generated revision and a partial index. Its rollback removes
  only those derived objects and their table-specific helper.
  Version 3 adds the optional fragmented layout and rejects existing segment
  columns with incompatible types. Its rollback requires a table with no
  fragmented documents.

  Version 4 adds a continuation header column and a scoped key index. Apply
  it after version 2. Its rollback removes only the derived objects.

  Version 5 adds indexed receipt rows. Its rollback requires a table with
  no indexed admission data, including expiry watermarks.
  Version 6 indexes effective lease horizons and ready or uncertain
  headers for supervised recovery. Update writers and run the header
  backfill to seed missing projections before applying version 6. Its
  rollback removes the index and its scope function.
  Unified schema version 1 applies Store SQL 7, which indexes pending timers.
  Roll back SQL 7 before SQL 6.
  """
  @spec migration_sql(:up | :down, keyword()) :: [String.t()]
  def migration_sql(direction, opts) do
    opts = Keyword.validate!(opts, [:version, table: @default_table])
    table = identifier!(opts[:table])

    case {Keyword.fetch!(opts, :version), direction} do
      {1, :up} ->
        [
          "CREATE TABLE IF NOT EXISTS #{table} (" <>
            "key text PRIMARY KEY, data text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now())"
        ]

      {1, :down} ->
        ["DROP TABLE IF EXISTS #{table}"]

      {2, direction} when direction in [:up, :down] ->
        header_migration(direction, table)

      {3, direction} when direction in [:up, :down] ->
        Segments.migration_sql(direction, table)

      {4, direction} when direction in [:up, :down] ->
        run_header_migration(direction, table)

      {5, direction} when direction in [:up, :down] ->
        Admissions.migration_sql(direction, table)

      {6, direction} when direction in [:up, :down] ->
        RecoveryScan.migration_sql(direction, table)

      {7, direction} when direction in [:up, :down] ->
        RecoveryScan.timer_sql(direction, table)

      _ ->
        raise ArgumentError, "unsupported Store.Postgres migration"
    end
  end

  defp run_header_migration(direction, table) do
    index = run_header_index(table)

    case direction do
      :up ->
        [
          "ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS continuation_header text",
          ~s|CREATE INDEX IF NOT EXISTS #{index} ON #{table} (key COLLATE "C") WHERE #{run_scope_filter()}|
        ]

      :down ->
        [
          "DROP INDEX IF EXISTS #{index}",
          "ALTER TABLE #{table} DROP COLUMN IF EXISTS continuation_header"
        ]
    end
  end

  defp run_header_index(table) do
    suffix = :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    "exagent_run_headers_v4_" <> suffix
  end

  defp header_migration(direction, table) do
    # Keep derived SQL identifiers within 63 bytes even for a maximal table name.
    suffix = :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    function = "exagent_revision_v2_" <> suffix
    index = "exagent_headers_v2_" <> suffix

    case direction do
      :up ->
        [
          "CREATE OR REPLACE FUNCTION #{function}(k text, body text) RETURNS text " <>
            ~S"""
            LANGUAGE plpgsql IMMUTABLE STRICT AS $fn$
            DECLARE snapshot json; rev json;
            BEGIN
              IF left(k, 6) COLLATE "C" <> 'agent:' THEN RETURN NULL; END IF;
              -- PostgreSQL JSON field access rejects an escaped NUL anywhere in a
              -- valid document. Mask that escape in this projection's scratch copy;
              -- pairs of escaped backslashes (e.g. a literal ID) are preserved.
              IF strpos(body, $u$\u0000$u$) > 0 THEN
                body := regexp_replace(body, $re$(?<!\\)((?:\\\\)*)\\u0000$re$, $rep$\1\\u0001$rep$, 'g');
              END IF;
              snapshot := body::json;
              IF snapshot->'record_version' IS NOT NULL THEN RETURN NULL; END IF;
              IF (snapshot->>'agent_id') COLLATE "C" IS DISTINCT FROM substr(k, 7) THEN RETURN '-1'; END IF;
              rev := snapshot->'revision';
              IF rev IS NULL THEN RETURN '0'; END IF;
              IF json_typeof(rev) = 'number' AND rev::text ~ '^(0|[1-9][0-9]*)$' THEN RETURN rev::text; END IF;
              RETURN '-1';
            EXCEPTION WHEN data_exception THEN RETURN '-1';
            END;
            $fn$
            """,
          """
          ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS snapshot_revision text
          GENERATED ALWAYS AS (#{function}(key, data)) STORED
          """,
          """
          CREATE INDEX IF NOT EXISTS #{index} ON #{table} (key COLLATE "C")
          WHERE snapshot_revision IS NOT NULL
          """
        ]

      :down ->
        [
          "ALTER TABLE #{table} DROP COLUMN IF EXISTS snapshot_revision",
          "DROP FUNCTION IF EXISTS #{function}(text, text)"
        ]
    end
  end

  defp agent_key(id), do: "agent:" <> to_string(id)
  defp session_key(id), do: "session:" <> to_string(id)

  defp save_snapshot({repo, _, segments?} = db, kind, id, revision, binary) do
    physical = Storage.physical({kind, id})

    transaction(repo, fn ->
      with :ok <- Retention.admit(db, physical, Subject.snapshot_operation(kind)),
           {:ok, {current, refs}} <- lock_snapshot(db, physical, binary),
           :ok <- snapshot_successor(current, binary, kind, id, revision) do
        if is_nil(current) and not segments? do
          {:ok, :ok}
        else
          with :ok <-
                 replace_document(
                   db,
                   physical,
                   refs,
                   binary,
                   {:snapshot, id, revision},
                   nil,
                   fragmented?(db, binary)
                 ),
               do: {:ok, :ok}
        end
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _} = error -> error
    end
  end

  defp lock_snapshot(db, key, binary) do
    with {:ok, {nil, nil}} <- lock_document(db, key),
         {:ok, false} <- insert_document(db, key, binary) do
      # The absent-row INSERT raced another writer. The winner now owns the
      # position and only an exact retry or its successor can replace it.
      case lock_document(db, key) do
        {:ok, {nil, _}} -> {:error, :superseded}
        result -> result
      end
    else
      {:ok, true} -> {:ok, {nil, nil}}
      result -> result
    end
  end

  defp snapshot_successor(nil, _, _, _, _), do: :ok

  defp snapshot_successor(bytes, bytes, _, _, _), do: :ok

  defp snapshot_successor(current, _bytes, kind, id, revision) do
    with {:ok, snapshot} <- Storage.snapshot(current, kind, id) do
      if snapshot.revision + 1 === revision, do: :ok, else: {:error, :superseded}
    end
  end

  defp delete_legacy({repo, table, _} = db, key) do
    transaction(repo, fn ->
      with :ok <- Retention.admit(db, key, :snapshot),
           {:ok, {binary, refs}} <- lock_document(db, key),
           :ok <- Storage.legacy_writable(binary),
           {:ok, %{rows: rows}} <- delete_snapshot_row(repo, table, key, binary, is_list(refs)) do
        case rows do
          [[^key]] ->
            {:ok, :ok}

          [] ->
            # The first read cannot lock an absent row. Only the validated body
            # qualifies for deletion, so check whether another writer filled it.
            with {:ok, {current, _}} <- lock_document(db, key),
                 :ok <- Storage.legacy_writable(current),
                 do: if(is_nil(current), do: {:ok, :ok}, else: {:error, :superseded})
        end
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  # The fragmented path already holds the root lock and validates the
  # reconstructed bytes. A missing row never qualifies for deletion.
  defp delete_snapshot_row(repo, table, key, binary, true) do
    private_query(
      repo,
      "DELETE FROM #{table} WHERE key = $1 AND $2::boolean RETURNING key",
      [key, is_binary(binary)]
    )
  end

  defp delete_snapshot_row(repo, table, key, binary, false) do
    private_query(
      repo,
      ~s|DELETE FROM #{table} WHERE key = $1 AND data COLLATE "C" = $2 RETURNING key|,
      [key, binary]
    )
  end

  @impl true
  def capabilities(_config),
    do: %{continuation: :atomic, durability: :durable, snapshot_cas: true}

  @doc false
  def purge_expired_retention(config, limit, cursor),
    do: config |> conf() |> Retention.purge_expired(limit, cursor)

  @impl true
  @doc false
  def retention_subject(config, key, action) do
    db = conf(config)

    with {:ok, {_, id} = physical} <- Subject.physical(key) do
      case action do
        :status -> Retention.fence_info(db, id)
        :inventory -> retention_inventory(db, key, physical)
        _ -> mutate_retention(db, key, physical, action)
      end
    end
  end

  @doc false
  def follow_ups(config, namespace, action) do
    db = conf(config)

    with :ok <- Scheduled.check_schema(db), do: follow_up_action(db, namespace, action)
  end

  defp follow_up_action(
         {repo, _, _} = db,
         namespace,
         {:schedule, id, ref, at, topic, source, cap, delays}
       ) do
    transaction(repo, fn ->
      with {:ok, subject} <- FollowUps.subject(namespace, id),
           :ok <- Retention.follow_up_lock(db, subject),
           {:ok, now} <- follow_up_source(db, namespace, id, subject, source),
           {:ok, row} <- FollowUps.row(namespace, subject, ref, at, topic) do
        Scheduled.access(db, namespace, {:schedule, row, cap, delays}, now)
      end
    end)
  end

  defp follow_up_action({repo, _, _} = db, namespace, {:cancel, id, ref, source}) do
    transaction(repo, fn ->
      with {:ok, subject} <- FollowUps.subject(namespace, id),
           :ok <- Retention.follow_up_lock(db, subject),
           {:ok, now} <- follow_up_source(db, namespace, id, subject, source) do
        Scheduled.access(db, namespace, {:cancel, subject, ref}, now)
      end
    end)
  end

  defp follow_up_action({repo, _, _} = db, namespace, {:cancel_all, id}) do
    transaction(repo, fn ->
      with {:ok, subject} <- FollowUps.subject(namespace, id),
           :ok <- Retention.follow_up_lock(db, subject) do
        Scheduled.access(db, namespace, {:cancel_all, subject}, nil)
      end
    end)
  end

  defp follow_up_action(db, namespace, {:list, id}) do
    with {:ok, subject} <- FollowUps.subject(namespace, id),
         {:ok, phase} <- Retention.status(db, subject),
         :ok <- Subject.allow(phase, :follow_up) do
      Scheduled.access(db, namespace, {:list, subject}, nil)
    end
  end

  defp follow_up_action(db, namespace, action), do: Scheduled.access(db, namespace, action, nil)

  defp follow_up_source({repo, _, _} = db, namespace, id, subject, source) do
    physical = "agent:" <> subject

    with {:ok, bytes} <- load_document(db, physical),
         {:ok, {%Record.Checked{record: record}, _}} <-
           locked_record(db, physical, bytes, {namespace, :agent, id}),
         {:ok, now} <- clock(repo),
         :ok <- FollowUps.check_source(record, source, now) do
      {:ok, now}
    end
  end

  defp retention_inventory({repo, _, _} = db, key, physical) do
    read = fn ->
      with {:ok, documents} <- Retention.documents(db, key, physical, " FOR SHARE"),
           {:ok, items} <-
             Forks.inventory(documents, fn member ->
               case load_document(db, Storage.physical(member)) do
                 {:error, :not_found} -> {:ok, nil}
                 result -> result
               end
             end),
           {:ok, pending} <- Scheduled.inventory(db, documents) do
        {:ok, Enum.sort(Enum.uniq(items ++ pending))}
      end
    end

    if repo.in_transaction?(), do: read.(), else: transaction(repo, read)
  end

  defp mutate_retention({repo, _, _} = db, key, {_, id} = physical, action) do
    if repo.in_transaction?() do
      {:error, {:unsupported, :transactional_delivery}}
    else
      transaction(repo, fn ->
        case action do
          :fence ->
            with {:ok, info} <- Retention.fence(db, key, id),
                 {:ok, {bytes, _}} <- lock_document(db, Storage.physical(physical)),
                 :ok <- Subject.check_kind(bytes, key, id),
                 {:ok, documents} <- Retention.documents(db, key, physical, " FOR UPDATE"),
                 {:ok, follow_ups} <- Scheduled.erase(db, documents),
                 do: {:ok, Map.put(info, :follow_ups, follow_ups)}

          {:erase, fence, expiring?} ->
            with {:ok, subject} <- Retention.lock_fence(db, id, fence) do
              Retention.finish(db, key, physical, subject, expiring?, fn member ->
                with {:ok, {bytes, _}} <- lock_document(db, Storage.physical(member)),
                     do: {:ok, bytes}
              end)
            end

          {:arm, token, ttl} ->
            Retention.arm(db, id, token, ttl)

          {:fork, destination, cut} ->
            fork_document(db, key, physical, destination, cut)

          {:discard_fork, generation} ->
            Retention.discard_fork(db, key, physical, generation, fn member ->
              case load_document(db, Storage.physical(member)) do
                {:error, :not_found} -> {:ok, nil}
                result -> result
              end
            end)
        end
      end)
    end
  end

  defp fork_document(db, {namespace, :agent, _} = key, {:agent, id} = source, destination, cut) do
    with {:ok, target} <- RuntimeIdentity.key(namespace, :agent, destination),
         :ok <- fork_destination(db, target),
         {:ok, generation} <- Retention.reserve_fork(db, id, target),
         :ok <- fork_destination(db, target),
         {:ok, {bytes, _}} <- lock_document(db, Storage.physical(source)),
         {:ok, seed, receipt, prompt} <- Fork.build(bytes, key, id, destination, cut),
         {:ok, binary} <- Storage.encode_snapshot(%{seed | agent_id: target}),
         :ok <- ExAgent.Retention.check_bytes(byte_size(binary), Record.max_bytes(), :history),
         {:ok, true} <- insert_document(db, agent_key(target), binary),
         :ok <- maybe_fragment_seed(db, target, seed.revision, binary) do
      {:ok, {receipt, prompt, generation}}
    else
      {:ok, false} -> {:error, :destination_exists}
      {:error, _} = error -> error
    end
  end

  defp fork_destination({repo, table, _}, target) do
    case private_query(repo, "SELECT 1 FROM #{table} WHERE key IN ($1, $2)", [
           agent_key(target),
           "admission:" <> target
         ]) do
      {:ok, %{rows: []}} -> :ok
      {:ok, _} -> {:error, :destination_exists}
      {:error, _} = error -> error
    end
  end

  defp maybe_fragment_seed(db, target, revision, binary) do
    if fragmented?(db, binary),
      do:
        replace_document(
          db,
          agent_key(target),
          nil,
          binary,
          {:snapshot, target, revision},
          nil,
          true
        ),
      else: :ok
  end

  @impl true
  def load_record(config, key) do
    {_, table, _} = db = conf(config)

    sql = fn segments? ->
      {source, fields} = record_projection(table, segments?)

      "SELECT #{Enum.join(fields, ", ")} FROM #{source} WHERE root.key = $1#{root_filter(segments?)}"
    end

    with {:ok, physical} <- Record.key(key) do
      case query_documents(db, sql, [Storage.physical(physical)], 0) do
        {:ok, %{rows: [row]}} ->
          with {:ok, {bytes, lease}} <- record_document(row),
               do: Storage.record(bytes, key, lease)

        {:ok, %{rows: []}} ->
          {:error, :not_found}

        {:error, _} = error ->
          error
      end
    end
  end

  defp load_document({repo, table, true}, key), do: Segments.load(repo, table, key)

  defp load_document({repo, table, false}, key) do
    case private_query(repo, "SELECT data FROM #{table} WHERE key = $1", [key]) do
      {:ok, %{rows: [[data]]}} ->
        case Segments.inline(data) do
          :segmented -> Segments.load(repo, table, key)
          result -> result
        end

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, _} = error ->
        error
    end
  end

  @impl true
  def turn_admission(config, {namespace, id}, key, action) do
    db = conf(config)

    with true <- Admission.valid_request?(key, action),
         {:ok, encoded} <- RuntimeIdentity.key(namespace, :agent, id) do
      admission_action(db, encoded, key, action)
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  defp admission_action({repo, table, _} = db, id, key, :lookup) do
    with {:ok, phase} <- Retention.status(db, id),
         :ok <- Subject.allow(phase, {:admission, :lookup}) do
      case Admissions.lookup(repo, table, "admission:" <> id, key) do
        {:advance, now} -> update_admission(db, id, key, :lookup, now)
        reply -> reply
      end
    end
  end

  defp admission_action(db, id, key, action), do: update_admission(db, id, key, action, 0)

  defp update_admission({repo, table, _} = db, id, key, action, observed) do
    # A new receipt, cancellation or higher expiry floor must survive the reply.
    if repo.in_transaction?() do
      {:error, {:unsupported, :transactional_delivery}}
    else
      case transaction(repo, fn ->
             with :ok <- Retention.admit(db, agent_key(id), {:admission, action}),
                  do:
                    Admissions.locked_action(
                      repo,
                      table,
                      "admission:" <> id,
                      key,
                      action,
                      observed
                    )
           end) do
        {:ok, reply} -> reply
        {:error, _} = error -> error
      end
    end
  end

  @impl true
  def transition(config, key, _, %{"operation" => "renew_lease"} = command) do
    {repo, table, _} = db = conf(config)

    with {:ok, physical} <- Record.key(key),
         {:ok, command} <- Transition.command(command) do
      physical = Storage.physical(physical)
      horizon = command["payload"]["lease_until"]

      transaction(repo, horizon, fn ->
        with :ok <- Retention.admit(db, physical, {:transition, "renew_lease"}),
             :ok <- Leases.lock_root(repo, table, physical),
             {:ok, {lease, now}} <- locked_lease(db, physical, key),
             {:ok, until_ms} <- Lease.extend(lease, command, now),
             :ok <- Leases.write(repo, table, physical, %{lease | "lease_until" => until_ms}) do
          {:ok, Lease.acknowledgement(until_ms, now)}
        end
      end)
      |> renewal_result(repo, horizon)
    end
  end

  def transition(config, key, expected, command) do
    {repo, _, _} = db = conf(config)

    with {:ok, physical} <- Record.key(key) do
      physical = Storage.physical(physical)

      transaction(repo, fn ->
        with :ok <- Retention.admit(db, physical, {:transition, Subject.operation(command)}),
             {:ok, {binary, refs}} <- lock_document(db, physical),
             {:ok, {current, lease?}} <-
               locked_transition_record(db, physical, binary, key, expected, command) do
          transition_locked(db, physical, key, current, refs, expected, command, lease?)
        end
      end)
    end
  end

  # These SQL errors confirm rejection of the transaction. Connection failures
  # can also lose the commit acknowledgement, so preserve those errors.
  defp renewal_result(
         {:error, %{__struct__: Postgrex.Error, postgres: %{code: code}}},
         repo,
         horizon
       )
       when code in [
              :lock_not_available,
              :query_canceled,
              :deadlock_detected,
              :serialization_failure
            ] do
    case clock(repo) do
      {:ok, now} when now >= horizon -> {:error, :lease_expired}
      _ -> {:error, :unavailable}
    end
  end

  defp renewal_result({:error, :not_found}, _repo, _horizon), do: {:error, :stale_owner}
  defp renewal_result(result, _repo, _horizon), do: result

  defp locked_lease({repo, table, _} = db, physical, key) do
    # The lock can wait behind a renewal that changes only the projection.
    # Read it with a fresh snapshot and sample the clock after obtaining the lock.
    sql = """
    SELECT data, #{@clock_sql}, #{@run_header_schema}
    FROM #{table} WHERE key = $3
    """

    case private_query(repo, sql, [table, run_header_index(table), Leases.key(physical)]) do
      {:ok, %{rows: [[bytes, now, schema?]]}} ->
        with {:ok, lease} <- lease_projection(bytes),
             {:ok, now} <- checked_clock(now, schema?),
             do: {:ok, {lease, now}}

      {:ok, %{rows: []}} ->
        with {:ok, bytes} <- load_document(db, physical),
             {:ok, record} <- Storage.record(bytes, key),
             {:ok, now} <- run_header_clock(repo, table),
             do: {:ok, {Lease.project(record), now}}

      {:error, _} = error ->
        error
    end
  end

  defp lease_projection(bytes) do
    case Jason.decode(bytes) do
      {:ok, lease} when is_map(lease) -> {:ok, lease}
      _ -> {:error, :invalid_record}
    end
  end

  defp locked_record({repo, table, _}, physical, bytes, key) do
    case Storage.checked_record(bytes, key) do
      {:ok, %Record.Checked{record: %{"execution" => %{"state" => "claimed"}}} = checked} ->
        with {:ok, lease} <- Leases.read(repo, table, physical),
             {:ok, checked} <- Record.overlay_lease(checked, lease) do
          {:ok, {checked, not is_nil(lease)}}
        end

      {:ok, record} ->
        {:ok, {record, false}}

      {:error, _} = error ->
        error
    end
  end

  defp locked_transition_record(db, "agent:" <> id = physical, bytes, key, expected, command) do
    if Map.has_key?(command["payload"], "fork_seed") do
      with {:ok, info} <- Retention.fence_info(db, id) do
        case Fork.transition_record(bytes, key, expected, command, info[:fork?] == true) do
          {:ok, {:fork_seed, _} = seed} -> {:ok, {seed, false}}
          {:ok, _} -> locked_record(db, physical, bytes, key)
          {:error, _} = error -> error
        end
      end
    else
      locked_record(db, physical, bytes, key)
    end
  end

  defp lock_document({repo, table, true}, key), do: Segments.lock(repo, table, key)

  defp lock_document({repo, table, false}, key) do
    with {:ok, data} <- locked_row(repo, table, key) do
      case Segments.inline(data) do
        :segmented -> Segments.lock(repo, table, key)
        {:ok, bytes} -> {:ok, {bytes, nil}}
        {:error, _} = error -> error
      end
    end
  end

  defp transition_locked(
         {repo, table, _} = db,
         physical,
         key,
         current,
         refs,
         expected,
         command,
         lease?
       ) do
    with {:ok, now} <- transition_clock(repo, table),
         {:ok, {result, binary}} <-
           Transition.apply_checked(current, key, expected, command, now),
         :ok <- consume_follow_up(db, physical, command, result.replayed, now) do
      cond do
        result.replayed ->
          {:ok, result}

        is_nil(result.record) ->
          case repo.query("DELETE FROM #{table} WHERE key = $1 RETURNING key", [physical]) do
            {:ok, %{rows: [[^physical]]}} -> {:ok, result}
            {:error, _} = error -> error
            _ -> {:error, :conflict}
          end

        is_nil(current) ->
          insert_record(db, physical, key, expected, command, binary)

        true ->
          with :ok <- timer_write_schema(repo, table, command, current, result.record),
               {:ok, result} <- write_record(db, physical, refs, result, binary),
               :ok <- sync_lease(db, physical, result.record, lease?, command["operation"]) do
            {:ok, result}
          end
      end
    end
  end

  defp consume_follow_up(_, _, _, true, _), do: :ok

  defp consume_follow_up(db, "agent:" <> subject, command, false, now),
    do: Scheduled.consume(db, subject, FollowUps.consumption(command), now)

  defp timer_write_schema(
         repo,
         table,
         %{
           "operation" => "outcome",
           "payload" => %{"outcome" => %{"data" => %{"deferral_version" => 1, "kind" => "timer"}}}
         },
         _,
         _
       ),
       do: RecoveryScan.check_timer_schema(repo, table)

  # Recovery and reconciliation can open the inbox after a timer's outcome
  # was recorded. Check the index again when publishing that horizon.
  defp timer_write_schema(
         _repo,
         _table,
         _command,
         %Record.Checked{record: %{"execution" => %{"state" => "pending"}}},
         _record
       ),
       do: :ok

  defp timer_write_schema(repo, table, _command, _current, %{"execution" => execution}) do
    if Deferral.next_timer(execution), do: RecoveryScan.check_timer_schema(repo, table), else: :ok
  end

  defp sync_lease({repo, table, _}, physical, record, _, "claim"),
    do: Leases.write(repo, table, physical, Lease.project(record))

  defp sync_lease(_, _, %{"execution" => %{"state" => "claimed"}}, _, _), do: :ok
  defp sync_lease(_, _, _, false, _), do: :ok
  defp sync_lease({repo, table, _}, physical, _, true, _), do: Leases.clear(repo, table, physical)

  defp write_record(db, physical, refs, result, binary) do
    fragmented? = fragmented?(db, binary)
    header = RunHeader.encode(result.record, fragmented?)

    with :ok <-
           replace_document(
             db,
             physical,
             refs,
             binary,
             {:record, result.record["record_version"]},
             header,
             fragmented?
           ) do
      {:ok, result}
    end
  end

  defp fragmented?({_, _, segments?}, binary),
    do: segments? and Segments.fragmented?(binary)

  defp replace_document({repo, table, segments?}, key, refs, bin, head, header, fragmented?)
       when segments? or is_list(refs) do
    manifest = if fragmented?, do: Segments.head(head)
    Segments.replace(repo, table, key, refs, bin, manifest, header, fragmented?)
  end

  defp replace_document({repo, table, false}, key, nil, bin, _head, header, false) do
    {assignment, params} =
      if header, do: {", continuation_header = $3", [key, bin, header]}, else: {"", [key, bin]}

    sql = """
    UPDATE #{table} SET data = $2, updated_at = clock_timestamp()#{assignment}
    WHERE key = $1 RETURNING key
    """

    case private_query(repo, sql, params) do
      {:ok, %{rows: [[^key]]}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :conflict}
    end
  end

  defp insert_document({repo, table, _}, key, bytes) do
    sql =
      "INSERT INTO #{table} (key, data) VALUES ($1, $2) ON CONFLICT (key) DO NOTHING RETURNING key"

    case private_query(repo, sql, [key, bytes]) do
      {:ok, %{rows: [[^key]]}} -> {:ok, true}
      {:ok, %{rows: []}} -> {:ok, false}
      {:ok, _} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  defp insert_record({repo, _, _} = db, physical, key, expected, command, binary) do
    with {:ok, inserted?} <- insert_document(db, physical, binary) do
      case inserted? do
        true ->
          # INSERT can wait for a competing uncommitted key whose transaction
          # ultimately rolls back. Revalidate time after obtaining that key;
          # this provisional row is still invisible outside our transaction.
          with {:ok, now} <- clock(repo),
               {:ok, {refreshed, bytes}} <-
                 Transition.apply_encoded(nil, key, expected, command, now) do
            write_record(db, physical, nil, refreshed, bytes)
          end

        false ->
          # A concurrent creator can win while our SELECT found no row. Re-read
          # under lock, allowing only identical receipt recovery or a conflict.
          with {:ok, {winner_bytes, _}} <- lock_document(db, physical),
               {:ok, {%Record.Checked{} = winner, _}} <-
                 locked_record(db, physical, winner_bytes, key),
               {:ok, now} <- clock(repo),
               {:ok, {result, _}} <-
                 Transition.apply_checked(winner, key, expected, command, now) do
            {:ok, result}
          else
            {:error, _} = error -> error
            _ -> {:error, :conflict}
          end
      end
    end
  end

  @impl true
  def scan_records(config, namespace, query) do
    with {:ok, {limit, after_key, projection}} <- Storage.scan_query(namespace, query) do
      {repo, table, segments?} = db = conf(config)
      prefix = agent_key(RuntimeIdentity.namespace_prefix(namespace))
      {op, lower} = keyset_start(prefix, after_key)

      sql = fn segment_columns? ->
        {source, fields} = scan_projection(table, segment_columns?, projection)

        # Seek only agent roots in this namespace before applying the limit.
        """
        SELECT key, #{Enum.join(fields, ", ")} FROM #{source}
        WHERE key COLLATE "C" #{op} $1 AND key COLLATE "C" < $2#{root_filter(segment_columns?)}
          AND #{run_scope_filter()}
        ORDER BY key COLLATE "C" LIMIT $3
        """
      end

      params = [lower, prefix_upper(prefix), limit + 1]

      with :ok <- check_scan_schema(db, projection),
           {:ok, %{rows: rows}} <-
             if(projection == :headers,
               do: private_query(repo, sql.(segments?), params),
               else: query_documents(db, sql, params, 1)
             ) do
        scan_page(rows, namespace, limit, projection)
      end
    end
  end

  defp check_scan_schema(db, :headers), do: require_run_header_schema(db)
  defp check_scan_schema(_db, :records), do: :ok

  @impl true
  def scan_recovery(config, namespace, limit, position, include_ready?) do
    {repo, table, _} = conf(config)

    RecoveryScan.scan(
      repo,
      table,
      namespace,
      limit,
      position,
      include_ready?,
      @clock_sql
    )
  end

  @doc stability: :candidate
  @doc """
  Verify SQL migration 6 and matching claimed roots and lease projections.
  If a table has open timers, verify its SQL 7 timer index. This read-only
  check uses existing run headers and lease keys. It reports the first
  orphaned or unexpected lease's physical key. Use `verify_run_headers/1`
  to detect imported journals without headers.
  """
  @spec check_recovery_schema(module() | {module(), keyword()}) :: :ok | {:error, term()}
  def check_recovery_schema(config) do
    {repo, table, _} = db = conf(config)
    with :ok <- require_run_header_schema(db), do: RecoveryScan.check_schema(repo, table)
  end

  @doc false
  def check_recovery_index(config) do
    {repo, table, _} = conf(config)
    RecoveryScan.check_recovery_index(repo, table)
  end

  @doc false
  def check_timer_schema(config) do
    {repo, table, _} = conf(config)
    RecoveryScan.check_timer_schema(repo, table)
  end

  defp scan_projection(table, _segments?, :headers),
    do: {table, ["continuation_header", "snapshot_revision <> '-1'"]}

  defp scan_projection(table, segments?, :records), do: record_projection(table, segments?)

  defp record_projection(table, segments?) do
    {_, fields} = document_projection(table, segments?)
    {"#{table} AS root", fields ++ [Leases.projection(table, "root")]}
  end

  defp record_document(row) do
    {fields, [lease]} = Enum.split(row, -1)
    with {:ok, bytes} <- decode_document(fields), do: {:ok, {bytes, lease}}
  end

  defp root_filter(true), do: " AND segment_parent IS NULL"
  defp root_filter(false), do: ""

  defp run_scope_filter,
    do: ~s|key COLLATE "C" LIKE '#{agent_key(RuntimeIdentity.reserved_prefix())}%'|

  defp scan_page(rows, namespace, limit, projection) do
    {page, lookahead} = Enum.split(rows, limit)
    decode = if projection == :headers, do: &scan_header/1, else: &scan_document/1

    with {:ok, fields} <- ExAgent.Store.Inventory.collect(page, decode) do
      cursor = if lookahead != [], do: fields |> List.last() |> elem(0)

      case projection do
        :headers -> Storage.header_page(fields, namespace, cursor)
        :records -> Storage.page(fields, namespace, cursor)
      end
    end
  end

  defp scan_header([key, header, snapshot?]) when is_binary(key) do
    # The v2 projection is NULL for record envelopes and -1 for bad snapshots.
    case {header, snapshot?} do
      {value, nil} -> {:ok, {key, value}}
      {nil, true} -> {:ok, {key, :snapshot}}
      _ -> {:error, :invalid_record}
    end
  end

  defp scan_header(_), do: {:error, :invalid_store_return}

  defp scan_document([_, nil | _]), do: {:error, :invalid_record}

  defp scan_document([key | fields]) when is_binary(key) do
    with {:ok, {bytes, lease}} <- record_document(fields), do: {:ok, {key, bytes, lease}}
  end

  defp scan_document(_), do: {:error, :invalid_store_return}

  @doc """
  Backfill continuation headers after applying unified migration 1 to an
  existing table. This requires the projection introduced by Store SQL 4.
  Reads one journal at a time through the configured layout and locks its
  root while repairing the header and seeding a missing lease projection.
  It leaves any renewed projection, the journal bytes, its revision,
  fragments and update time intact. If interrupted, rerun the operation.

  Run with the same Repo and table as the writers.
  """
  @spec rebuild_run_headers(module() | {module(), keyword()}) :: :ok | {:error, term()}
  def rebuild_run_headers(config), do: maintain_run_headers(conf(config), :rebuild)

  @doc """
  Read each eligible journal and compare its projected header to the current
  stored header. This is a read-only table scan with bounded journal reads.
  Run after backfill and before starting the writers, or as an explicit
  integrity check. Stops at the first unreadable journal or mismatched header.

  A missing SQL 4 column or index returns `{:error, {:store_migration_required, 4}}`.
  A journal without a header returns
  `{:error, {:run_header_missing, %{namespace: namespace, id: id}}}`.
  The identity comes from the validated journal key.
  """
  @spec verify_run_headers(module() | {module(), keyword()}) :: :ok | {:error, term()}
  def verify_run_headers(config), do: maintain_run_headers(conf(config), :verify)

  defp maintain_run_headers(db, mode) do
    with :ok <- require_run_header_schema(db), do: maintain_run_headers(db, mode, "")
  end

  defp require_run_header_schema({repo, table, _}) do
    case private_query(repo, "SELECT " <> @run_header_schema, [table, run_header_index(table)]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, {:store_migration_required, 4}}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp maintain_run_headers({repo, table, segments?} = db, mode, after_key) do
    sql = """
    SELECT key FROM #{table}
    WHERE key COLLATE "C" > $1#{root_filter(segments?)} AND #{run_scope_filter()}
      AND (snapshot_revision IS NULL OR snapshot_revision = '-1' OR continuation_header IS NOT NULL)
    ORDER BY key COLLATE "C" LIMIT 100
    """

    with {:ok, %{rows: rows}} <- private_query(repo, sql, [after_key]),
         :ok <- maintain_header_rows(db, mode, rows) do
      case List.last(rows) do
        [key] when length(rows) == 100 -> maintain_run_headers(db, mode, key)
        _ -> :ok
      end
    end
  end

  defp maintain_header_rows(db, mode, rows) do
    Enum.reduce_while(rows, :ok, fn ["agent:" <> id = physical], :ok ->
      result =
        case RuntimeIdentity.decode(id) do
          {:ok, {_, :agent, _} = key} -> maintain_header(db, mode, physical, id, key)
          _ -> :ok
        end

      case result do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp maintain_header({repo, table, _} = db, :rebuild, physical, id, key) do
    sql = """
    UPDATE #{table} SET continuation_header = $2
    WHERE key = $1 AND continuation_header COLLATE "C" IS DISTINCT FROM $2
    RETURNING continuation_header
    """

    case transaction(repo, fn ->
           with {:ok, {bytes, refs}} when not is_nil(bytes) <- lock_document(db, physical),
                {:ok, {header, record}} <-
                  Storage.run_header_and_record(bytes, key, id, not is_nil(refs)),
                :ok <- Leases.seed(repo, table, physical, record) do
             expected = if header != :snapshot, do: header

             case private_query(repo, sql, [physical, expected]) do
               {:ok, %{rows: rows}} when rows in [[], [[expected]]] -> {:ok, :ok}
               {:error, _} = error -> error
               _ -> {:error, :invalid_store_return}
             end
           else
             # A root that disappeared after the key scan is unlocked. A
             # new lifetime can occupy the key before our next statement.
             {:ok, {nil, _}} -> {:ok, :ok}
             {:error, _} = error -> error
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, _} = error -> error
    end
  end

  defp maintain_header({_, table, _} = db, :verify, physical, id, key) do
    sql = fn segments? ->
      {source, fields} = document_projection(table, segments?)

      """
      SELECT #{Enum.join(fields, ", ")}, continuation_header FROM #{source}
      WHERE key = $1#{root_filter(segments?)}
      """
    end

    case query_documents(db, sql, [physical], 0) do
      {:ok, %{rows: [row]}} ->
        {document, [stored]} = Enum.split(row, -1)
        segmented? = match?([_, _, digest] when is_binary(digest), document)

        with {:ok, bytes} <- decode_document(document),
             {:ok, expected} <- journal_header(bytes, key, id, segmented?),
             do: RunHeader.verify(stored, expected, key)

      {:ok, %{rows: []}} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp journal_header(bytes, key, id, segmented?) do
    case Storage.project_run_header(bytes, key, id, segmented?) do
      {:ok, :snapshot} -> {:ok, nil}
      result -> result
    end
  end

  defp locked_row(repo, table, key) do
    case private_query(repo, "SELECT data FROM #{table} WHERE key = $1 FOR UPDATE", [key]) do
      {:ok, %{rows: [[binary]]}} -> {:ok, binary}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  @impl true
  def recovery_clock(config) do
    {repo, _, _} = conf(config)
    clock(repo)
  end

  defp clock(repo) do
    case private_query(repo, "SELECT " <> @clock_sql, []) do
      {:ok, %{rows: [[now]]}} when is_integer(now) -> {:ok, now}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_clock}
    end
  end

  # Sample the lease clock after locking the journal, as for every C7 command.
  # Checking the schema in the same query adds no round trip to the transaction.
  defp run_header_clock(repo, table) do
    sql = "SELECT #{@clock_sql}, #{@run_header_schema}"

    case private_query(repo, sql, [table, run_header_index(table)]) do
      {:ok, %{rows: [[now, schema?]]}} -> checked_clock(now, schema?)
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_clock}
    end
  end

  defp transition_clock(repo, table) do
    sql = "SELECT #{@clock_sql}, #{@run_header_schema}, #{FormatState.projection(table)}"

    case private_query(repo, sql, [table, run_header_index(table)]) do
      {:ok, %{rows: [[now, schema?, bytes]]}} ->
        with {:ok, now} <- checked_clock(now, schema?),
             {:ok, _} <- FormatState.write_level(bytes),
             do: {:ok, now}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_store_clock}
    end
  end

  defp checked_clock(now, true) when is_integer(now), do: {:ok, now}
  defp checked_clock(_, false), do: {:error, {:store_migration_required, 4}}
  defp checked_clock(_, _), do: {:error, :invalid_store_clock}

  defp transaction(repo, fun), do: transaction(repo, nil, fun)

  defp transaction(repo, renewal_horizon, fun) do
    repo.transaction(
      fn ->
        result = with :ok <- transaction_timeouts(repo, renewal_horizon), do: fun.()

        case result do
          {:ok, value} -> value
          {:error, reason} -> repo.rollback(reason)
        end
      end,
      timeout: @transaction_timeout_ms
    )
  end

  defp transaction_timeouts(repo, nil) do
    with {:ok, _} <-
           repo.query("SET LOCAL statement_timeout = '#{@transaction_timeout_ms}ms'", []),
         do: :ok
  end

  defp transaction_timeouts(repo, horizon) do
    # Derive the lock wait from SQL time. An elapsed horizon can still name
    # an old epoch, so allow a minimal lock wait to compare the current owner.
    sql = """
    SELECT set_config('statement_timeout', '#{@transaction_timeout_ms}ms', true),
           set_config('lock_timeout',
             least(greatest($1::bigint - now_ms, 1), #{@renewal_lock_timeout_ms})::text || 'ms',
             true)
    FROM (SELECT #{@clock_sql} AS now_ms) AS store_clock
    """

    case private_query(repo, sql, [horizon]) do
      {:ok, %{rows: [[_, _]]}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_clock}
    end
  end
end
