defmodule ExAgent.Store.Postgres do
  @moduledoc """
  A durable `ExAgent.Store` backed by PostgreSQL, for resume across crashes and
  multiple nodes.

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
      # 2) in a locked Ecto migration or a single release task before replicas start:
      :ok = ExAgent.Store.Postgres.migrate(MyApp.Repo)
      # 3) use it:
      ExAgent.AgentSupervisor.start_agent(
        agent: agent_template,
        agent_id: "dm",
        store: {ExAgent.Store.Postgres, MyApp.Repo}
      )

  The snapshots table is `exagent_snapshots` by default; override it with
  `{ExAgent.Store.Postgres, {MyApp.Repo, table: "my_snapshots"}}`.

  After applying SQL migration 3, use `{MyApp.Repo, segments: true}` as the
  Store config to write large records and snapshots as immutable fragments.
  The same config reads inline rows from earlier versions. Switch all owners
  of that table together before enabling fragmented writes.

  ## Why not own the database?

  A library shouldn't own your connection pool, credentials or migrations. The
  repo comes from your app; exAgent only issues parameterized SQL against one
  table.
  """

  @behaviour ExAgent.Store

  alias ExAgent.Server.{Admission, Snapshot}
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Continuation.{Record, Storage, Transition}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Segments

  @default_table "exagent_snapshots"

  defp private_query(repo, sql, params) do
    repo.query(sql, params, log: false, telemetry_event: nil)
  end

  defp conf(repo) when is_atom(repo), do: conf({repo, []})

  defp conf({repo, opts}) when is_atom(repo) do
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
    {repo, table, segments?} = conf(config)
    {predicate, params} = inventory_filter(namespace)
    {source, cols} = document_projection(table, segments?)
    sql = "SELECT key, #{Enum.join(cols, ", ")} FROM #{source} WHERE " <> predicate

    ExAgent.Store.protect(
      fn ->
        with {:ok, %{rows: rows}} <- private_query(repo, sql, params) do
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
    do: {"#{table} AS root", [Segments.projection(table, "root"), "root.segment_digest"]}

  defp decode_document([bytes]), do: {:ok, bytes}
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

    {op, lower} =
      if is_nil(after_key) or agent_key(after_key) < prefix,
        do: {">=", prefix},
        else: {">", agent_key(after_key)}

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

  @doc """
  Install the snapshot table and its derived header projection. Version 2
  computes headers for existing rows and builds an index under a table lock.

  Call this from a versioned Ecto migration with migration locking enabled, or
  from a single release task before starting the replicas. If several nodes
  first create the same table concurrently, PostgreSQL can return
  `unique_violation`. Once creation has committed, repeating the call is safe.
  """
  @spec migrate(module(), String.t()) :: :ok | {:error, term()}
  def migrate(repo, table \\ @default_table) do
    statements = for v <- [1, 2], sql <- migration_sql(:up, version: v, table: table), do: sql

    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case repo.query(sql, []) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  PostgreSQL statements for one immutable migration version.
  Version 1 creates the snapshots table. Its rollback deletes that table and its contents.
  Version 2 adds a generated revision and a partial index. Its rollback removes
  only those derived objects and their table-specific helper.
  Version 3 adds the optional fragmented layout. Its rollback requires a table
  with no fragmented documents.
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

      _ ->
        raise ArgumentError, "unsupported Store.Postgres migration"
    end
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

  defp save_snapshot({repo, table, false}, kind, id, _revision, binary),
    do: save_legacy(repo, table, Storage.physical({kind, id}), binary)

  defp save_snapshot({repo, _, true} = db, kind, id, revision, binary) do
    physical = Storage.physical({kind, id})

    transaction(repo, fn ->
      with {:ok, {current, refs}} <- lock_snapshot(db, physical, binary),
           :ok <- snapshot_successor(current, binary, kind, id, revision),
           :ok <- replace_document(db, physical, refs, binary, {:snapshot, id, revision}) do
        {:ok, :ok}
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

  defp save_legacy(repo, table, key, binary) do
    sql =
      "INSERT INTO #{table} (key, data) VALUES ($1, $2) " <>
        "ON CONFLICT (key) DO UPDATE SET data = EXCLUDED.data, updated_at = now() " <>
        "WHERE NOT (#{table}.data::jsonb ? 'record_version') AND " <>
        "NOT (#{Segments.manifest_sql("#{table}.data")}) AND " <>
        "(#{table}.data = EXCLUDED.data OR " <>
        "COALESCE((#{table}.data::jsonb ->> 'revision')::numeric, 0) + 1 = " <>
        "(EXCLUDED.data::jsonb ->> 'revision')::numeric) RETURNING key"

    case private_query(repo, sql, [key, binary]) do
      {:ok, %{rows: [[^key]]}} ->
        :ok

      {:ok, %{rows: []}} ->
        case repo.query("SELECT data::jsonb ? 'record_version' FROM #{table} WHERE key = $1", [
               key
             ]) do
          {:ok, %{rows: [[true]]}} -> {:error, :atomic_record_required}
          {:ok, _} -> {:error, :superseded}
          error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  defp delete_legacy({repo, table, segments?} = db, key) do
    transaction(repo, fn ->
      with {:ok, {binary, _}} <- lock_document(db, key),
           :ok <- legacy_writable(binary),
           {:ok, %{rows: rows}} <- delete_snapshot_row(repo, table, key, binary, segments?) do
        case rows do
          [[^key]] ->
            {:ok, :ok}

          [] ->
            # The first read cannot lock an absent row. Only the validated body
            # qualifies for deletion, so check whether another writer filled it.
            with {:ok, {current, _}} <- lock_document(db, key),
                 :ok <- legacy_writable(current),
                 do: if(is_nil(current), do: {:ok, :ok}, else: {:error, :superseded})
        end
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp legacy_writable(binary) do
    with :ok <- Storage.legacy_writable(binary) do
      if Segments.manifest?(binary), do: {:error, :invalid_snapshot}, else: :ok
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

  @impl true
  def load_record(config, key) do
    db = conf(config)

    with {:ok, physical} <- Record.key(key),
         {:ok, binary} <- load_document(db, Storage.physical(physical)) do
      Storage.record(binary, key)
    end
  end

  defp load_document({repo, table, true}, key), do: Segments.load(repo, table, key)

  defp load_document({repo, table, false}, key) do
    case private_query(repo, "SELECT data FROM #{table} WHERE key = $1", [key]) do
      {:ok, %{rows: [[binary]]}} -> {:ok, binary}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @impl true
  def turn_admission(config, {namespace, id}, key, action) do
    {repo, table, _} = conf(config)

    with {:ok, encoded} <- RuntimeIdentity.key(namespace, :agent, id) do
      admission_row(repo, table, "admission:" <> encoded, key, action)
    end
  end

  defp admission_row(repo, table, "admission:" <> scope = physical, key, :lookup) do
    sql =
      "SELECT (SELECT data FROM #{table} WHERE key = $1), floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"

    with {:ok, %{rows: [[bytes, now]]}} <- private_query(repo, sql, [physical]),
         {:ok, journal} <-
           if(is_nil(bytes), do: {:ok, Admission.blank()}, else: Admission.decode(bytes, scope)) do
      case Admission.apply_action(journal, key, :lookup, now) do
        {reply, ^journal} -> reply
        {_, _} -> update_admission(repo, table, physical, key, :lookup, now)
      end
    end
  end

  defp admission_row(repo, table, physical, key, action),
    do: update_admission(repo, table, physical, key, action, 0)

  defp update_admission(repo, table, "admission:" <> scope = physical, key, action, observed_at) do
    # A new receipt or a higher expiry floor must survive the reply.
    if repo.in_transaction?() do
      {:error, {:unsupported, :transactional_delivery}}
    else
      result =
        transaction(repo, fn ->
          with {:ok, _} <-
                 private_query(
                   repo,
                   "INSERT INTO #{table} (key, data) VALUES ($1, $2) ON CONFLICT (key) DO NOTHING",
                   [physical, Admission.encode(Admission.blank(), scope)]
                 ),
               {:ok, bytes} <- locked_row(repo, table, physical),
               {:ok, journal} <- Admission.decode(bytes, scope),
               {:ok, now} <- clock(repo) do
            # Keep the time observed by the initial lookup if the clock moved
            # backwards while acquiring the lock.
            case Admission.apply_action(journal, key, action, max(now, observed_at)) do
              {{:error, _} = error, ^journal} ->
                error

              {reply, ^journal} ->
                {:ok, reply}

              {reply, next} ->
                write_admission(repo, table, physical, Admission.encode(next, scope), reply)
            end
          end
        end)

      case result do
        {:ok, reply} -> reply
        {:error, _} = error -> error
      end
    end
  end

  defp write_admission(repo, table, physical, bytes, reply) do
    sql =
      "UPDATE #{table} SET data = $2, updated_at = clock_timestamp() WHERE key = $1 RETURNING key"

    case private_query(repo, sql, [physical, bytes]) do
      {:ok, %{rows: [[^physical]]}} -> {:ok, reply}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  @impl true
  def transition(config, key, expected, command) do
    {repo, _, _} = db = conf(config)

    with {:ok, physical} <- Record.key(key) do
      physical = Storage.physical(physical)

      transaction(repo, fn ->
        with {:ok, {binary, refs}} <- lock_document(db, physical),
             {:ok, current} <- Storage.record(binary, key) do
          transition_locked(db, physical, key, current, refs, expected, command)
        end
      end)
    end
  end

  defp lock_document({repo, table, true}, key), do: Segments.lock(repo, table, key)

  defp lock_document({repo, table, false}, key) do
    with {:ok, binary} <- locked_row(repo, table, key), do: {:ok, {binary, nil}}
  end

  defp transition_locked({repo, table, _} = db, physical, key, current, refs, expected, command) do
    with {:ok, now} <- clock(repo),
         {:ok, result} <- Transition.apply(current, key, expected, command, now) do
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
          insert_record(db, physical, key, expected, command, result)

        true ->
          write_record(db, physical, key, refs, result)
      end
    end
  end

  defp write_record(db, physical, key, refs, result) do
    with {:ok, binary} <- Record.encode(result.record, key),
         :ok <-
           replace_document(
             db,
             physical,
             refs,
             binary,
             {:record, result.record["record_version"]}
           ) do
      {:ok, result}
    end
  end

  defp replace_document({repo, table, true}, key, refs, bin, head),
    do: Segments.replace(repo, table, key, refs, bin, Segments.head(head))

  defp replace_document({repo, table, false}, key, nil, bin, _head) do
    sql =
      "UPDATE #{table} SET data = $2, updated_at = clock_timestamp() WHERE key = $1 RETURNING key"

    case private_query(repo, sql, [key, bin]) do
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

  defp insert_record({repo, _, _} = db, physical, key, expected, command, result) do
    with {:ok, binary} <- Record.encode(result.record, key),
         {:ok, inserted?} <- insert_document(db, physical, binary) do
      case inserted? do
        true ->
          # INSERT can wait for a competing uncommitted key whose transaction
          # ultimately rolls back. Revalidate time after obtaining that key;
          # this provisional row is still invisible outside our transaction.
          with {:ok, now} <- clock(repo),
               {:ok, refreshed} <- Transition.apply(nil, key, expected, command, now) do
            write_record(db, physical, key, nil, refreshed)
          end

        false ->
          # A concurrent creator can win while our SELECT found no row. Re-read
          # under lock, allowing only identical receipt recovery or a conflict.
          with {:ok, {winner_bytes, _}} <- lock_document(db, physical),
               {:ok, winner} when not is_nil(winner) <- Storage.record(winner_bytes, key),
               {:ok, now} <- clock(repo) do
            Transition.apply(winner, key, expected, command, now)
          else
            {:error, _} = error -> error
            _ -> {:error, :conflict}
          end
      end
    end
  end

  @impl true
  def scan_records(config, namespace, query) do
    {repo, table, segments?} = conf(config)
    {source, fields} = document_projection(table, segments?)

    # Other namespaces still advance the cursor. Only matching roots project
    # their bodies, and the internal fragment keys stay outside the scan.
    scope = ~s|left(key, length($3)) COLLATE "C" = $3 OR left(key, length($4)) COLLATE "C" = $4|
    projected = Enum.map_join(fields, ", ", &"CASE WHEN #{scope} THEN #{&1} END")
    roots = if segments?, do: " AND segment_parent IS NULL", else: ""
    sql = "SELECT key, #{projected} FROM #{source} WHERE key > $1#{roots} ORDER BY key LIMIT $2"

    with {:ok, {limit, after_key}} <- Storage.scan_query(query),
         :ok <- ExAgent.RuntimeIdentity.validate(namespace, ""),
         prefix = ExAgent.RuntimeIdentity.namespace_prefix(namespace),
         {:ok, %{rows: rows}} <-
           private_query(repo, sql, [
             after_key || "",
             limit,
             prefix && Storage.physical({:agent, prefix}),
             prefix && Storage.physical({:session, prefix})
           ]),
         {:ok, documents} <- ExAgent.Store.Inventory.collect(rows, &scan_document/1) do
      cursor = if length(rows) == limit, do: rows |> List.last() |> hd(), else: nil

      Storage.page(documents, namespace, cursor)
    end
  end

  defp scan_document([key, nil]), do: {:ok, {key, :not_projected}}
  defp scan_document([key, nil, nil]), do: {:ok, {key, :not_projected}}

  defp scan_document([key | fields]) do
    with {:ok, bytes} <- decode_document(fields), do: {:ok, {key, bytes}}
  end

  defp locked_row(repo, table, key) do
    case private_query(repo, "SELECT data FROM #{table} WHERE key = $1 FOR UPDATE", [key]) do
      {:ok, %{rows: [[binary]]}} -> {:ok, binary}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp clock(repo) do
    case repo.query("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint", []) do
      {:ok, %{rows: [[now]]}} when is_integer(now) -> {:ok, now}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_clock}
    end
  end

  defp transaction(repo, fun) do
    repo.transaction(
      fn ->
        result =
          with {:ok, _} <- repo.query("SET LOCAL statement_timeout = '5000ms'", []), do: fun.()

        case result do
          {:ok, value} -> value
          {:error, reason} -> repo.rollback(reason)
        end
      end,
      timeout: 5_000
    )
  end
end
