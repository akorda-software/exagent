defmodule ExAgent.Store.Postgres.Recovery do
  @moduledoc false

  alias ExAgent.Continuation.RecoveryIndex
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Leases

  @root "agent:" <> RuntimeIdentity.reserved_prefix()
  @lease Leases.key("")
  @lease_root @lease <> @root
  @scope_pattern ~S/^\[("(?:[^"\\]|\\.)*"),/
  @escaped_nul ~S|$nul$\u0000$nul$, $replacement$\u0001$replacement$|

  # Merge the two indexed ranges by the root key. Within the lease range the
  # physical key has a fixed prefix, so its index preserves the root order.
  def scan(repo, table, namespace, limit, position, include_ready?, clock) do
    {at, root_key} = RecoveryIndex.start(position, include_ready?)
    key = if at >= 0, do: Leases.key(root_key), else: root_key
    scope = :crypto.hash(:sha256, Jason.encode!(namespace))

    sql = """
    WITH sample AS MATERIALIZED (
      SELECT #{clock} AS now, #{index_ready(table, index_name(table))} AS ready,
             #{index_ready(table, timer_index(table))} AS timers
    ), diagnosed AS MATERIALIZED (
      SELECT sample.*,
             CASE WHEN ready AND NOT timers THEN
               EXISTS (#{open_timer_query(table, "#{scope_function(table)}(key) = $1")})
             ELSE false END AS timer_schema_missing
      FROM sample
    )
    SELECT sample.now, sample.ready, candidate.horizon, candidate.root_key, root.continuation_header,
           CASE WHEN candidate.lease THEN #{lease_issue("root")} END, sample.timer_schema_missing
    FROM diagnosed AS sample
    LEFT JOIN LATERAL (
      SELECT * FROM (
        (SELECT #{horizon()} AS horizon, #{lease_root?()} AS lease,
                CASE WHEN #{lease_root?()} THEN substr(key, #{byte_size(@lease) + 1})
                     ELSE key END AS root_key
         FROM #{table}
         WHERE sample.ready AND (#{indexed?()}) AND #{scope_function(table)}(key) = $1
           AND (#{horizon()}, key COLLATE "C") > ($2::bigint, $3::text COLLATE "C")
           AND #{horizon()} <= sample.now
         ORDER BY horizon, key COLLATE "C"
         LIMIT $4)
        UNION ALL
        (SELECT #{timer_horizon()} AS horizon, false AS lease, key AS root_key
         FROM #{table}
         WHERE sample.ready AND sample.timers AND (#{timer_indexed?()})
           AND #{scope_function(table)}(key) = $1
           AND (#{timer_horizon()}, key COLLATE "C") > ($2::bigint, $5::text COLLATE "C")
           AND #{timer_horizon()} <= sample.now
         ORDER BY horizon, key COLLATE "C"
         LIMIT $4)
      ) AS merged
      ORDER BY horizon, root_key COLLATE "C"
      LIMIT $4
    ) AS candidate ON true
    LEFT JOIN #{table} AS root ON root.key = candidate.root_key
    ORDER BY candidate.horizon, candidate.root_key COLLATE "C"
    """

    # Recurrent pages share one prepared statement slot per connection.
    # The namespace, cursor and limit are parameters; the clock runs on each page.
    case query(repo, sql, [scope, at, key, limit + 1, root_key],
           cache_statement: "exagent_recovery_scan"
         ) do
      {:ok, %{rows: [[_, false, nil, nil, nil, nil, _]]}} ->
        {:error, {:store_migration_required, 6}}

      {:ok, %{rows: [[now, true, nil, nil, nil, nil, missing?]]}} ->
        page([], namespace, limit, now, missing?)

      {:ok, %{rows: [[now, true, _, _, _, _, missing?] | _] = rows}} ->
        rows =
          Enum.map(rows, fn
            [^now, true, at, key, header, nil, ^missing?] -> {at, key, header}
            [^now, true, at, key, _, issue, ^missing?] -> {at, key, {:lease_issue, issue}}
          end)

        page(rows, namespace, limit, now, missing?)

      {:error, %{__struct__: Postgrex.Error, postgres: %{code: :undefined_function}}} ->
        {:error, {:store_migration_required, 6}}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_store_return}
    end
  end

  defp page(rows, namespace, limit, now, false),
    do: RecoveryIndex.page(rows, namespace, limit, now)

  defp page(rows, namespace, limit, now, true) do
    with {:ok, page} <- RecoveryIndex.page(rows, namespace, limit, now),
         do: {:ok, %{page | issues: [RecoveryIndex.timer_schema_issue() | page.issues]}}
  end

  def check_schema(repo, table) do
    with :ok <- check_recovery_index(repo, table),
         :ok <- verify_leases(repo, table),
         {:ok, %{rows: [[false]]}} <- query(repo, "SELECT EXISTS (#{missing_lease(table)})", []) do
      check_recovery_timers(repo, table)
    else
      {:ok, _} -> {:error, {:store_migration_required, 6}}
      {:error, _} = error -> error
    end
  end

  defp check_recovery_timers(repo, table) do
    sql = """
    SELECT CASE WHEN #{index_ready(table, timer_index(table))} THEN false
                ELSE EXISTS (#{open_timer_query(table)}) END
    """

    case query(repo, sql, []) do
      {:ok, %{rows: [[false]]}} -> :ok
      {:ok, %{rows: [[true]]}} -> {:error, {:store_migration_required, 7}}
      {:error, _} = error -> error
    end
  end

  def open_timers?(repo, table) do
    with {:ok, %{rows: [[open?]]}} <-
           query(repo, "SELECT EXISTS (#{open_timer_query(table)})", []),
         do: {:ok, open?}
  end

  defp open_timer_query(table, scope_filter \\ "true"),
    do: "SELECT 1 FROM #{table} WHERE (#{timer_indexed?()}) AND #{scope_filter}"

  def check_recovery_index(repo, table), do: check_index(repo, table, index_name(table), 6)

  def check_timer_schema(repo, table), do: check_index(repo, table, timer_index(table), 7)

  defp check_index(repo, table, index, version) do
    sql = "SELECT " <> index_ready_sql("$1::text", "$2")

    case query(repo, sql, [table, index]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, _} -> {:error, {:store_migration_required, version}}
      {:error, _} = error -> error
    end
  end

  def timer_sql(:up, table) do
    [
      """
      CREATE INDEX IF NOT EXISTS #{timer_index(table)}
        ON #{table} (#{scope_function(table)}(key), (#{timer_horizon()}), key COLLATE "C")
        WHERE #{timer_indexed?()}
      """
    ]
  end

  def timer_sql(:down, table), do: ["DROP INDEX IF EXISTS #{timer_index(table)}"]

  def migration_sql(:up, table) do
    function = scope_function(table)
    index = index_name(table)

    [
      """
      CREATE OR REPLACE FUNCTION #{function}(physical text) RETURNS bytea
      LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $scope$
      DECLARE
        b64 text := translate(substr(physical,
          strpos(physical, '#{RuntimeIdentity.reserved_prefix()}') + #{byte_size(RuntimeIdentity.reserved_prefix())}),
          '-_', '+/');
      BEGIN
        RETURN pg_catalog.sha256(convert_to(substring(
          convert_from(decode(rpad(b64, length(b64) + (4 - length(b64) % 4) % 4, '='), 'base64'), 'UTF8')
          FROM $namespace$#{@scope_pattern}$namespace$), 'UTF8'));
      EXCEPTION WHEN data_exception THEN
        RETURN NULL;
      END
      $scope$
      """,
      """
      DO $recovery$
      BEGIN
        LOCK TABLE #{table} IN SHARE ROW EXCLUSIVE MODE;
        IF EXISTS (#{missing_lease(table)}) THEN
          RAISE EXCEPTION 'Recovery index 6 requires Store.Postgres.rebuild_run_headers/1 for existing claims';
        END IF;

        CREATE INDEX IF NOT EXISTS #{index}
          ON #{table} (#{function}(key), (#{horizon()}), key COLLATE "C")
          WHERE #{indexed?()};
      END
      $recovery$
      """
    ]
  end

  def migration_sql(:down, table) do
    [
      "DROP INDEX IF EXISTS #{index_name(table)}",
      "DROP FUNCTION IF EXISTS #{scope_function(table)}(text)"
    ]
  end

  defp query(repo, sql, params, opts \\ []),
    do: repo.query(sql, params, [log: false, telemetry_event: nil] ++ opts)

  defp verify_leases(repo, table) do
    sql = """
    SELECT lease.key, #{lease_issue("root")} AS issue
    FROM #{table} AS lease
    LEFT JOIN #{table} AS root ON root.key = substr(lease.key, #{byte_size(@lease) + 1})
    WHERE left(lease.key, #{byte_size(@lease_root)}) = '#{@lease_root}'
      AND (root.key IS NULL OR (#{claimed_status("root")}) IS NOT TRUE)
    ORDER BY lease.key COLLATE "C" LIMIT 1
    """

    case query(repo, sql, []) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, %{rows: [[key, reason]]}} ->
        {:error, {:invalid_lease_projection, RecoveryIndex.lease_issue(key, reason)}}

      {:error, _} = error ->
        error
    end
  end

  defp lease_issue(root) do
    """
    CASE WHEN #{root}.key IS NULL THEN 'orphan_lease'
         WHEN (#{claimed_status(root)}) IS NOT TRUE THEN 'unexpected_lease' END
    """
  end

  defp claimed_status(root),
    do: "#{json("#{root}.continuation_header")}->>5 IN ('claimed', 'executing')"

  defp missing_lease(table) do
    """
    SELECT root.key FROM #{table} AS root
    WHERE left(root.key, #{byte_size(@root)}) = '#{@root}'
      AND #{json("root.continuation_header")}->>5 IN ('claimed', 'executing')
      AND NOT EXISTS (SELECT 1 FROM #{table} AS lease WHERE lease.key = '#{@lease}' || root.key)
    """
  end

  defp horizon do
    """
    CASE WHEN #{lease_root?()} THEN (#{json("data")}->>'lease_until')::bigint
         WHEN #{json("continuation_header")}->>5 = 'ready' THEN -2::bigint
         ELSE -1::bigint END
    """
    |> String.trim()
  end

  defp indexed?,
    do:
      "#{lease_root?()} OR " <>
        "(left(key, #{byte_size(@root)}) = '#{@root}' AND " <>
        "#{json("continuation_header")}->>5 IN ('ready', 'uncertain'))"

  defp timer_horizon, do: "(#{json("continuation_header")}->>9)::bigint"

  defp timer_indexed?,
    do:
      "left(key, #{byte_size(@root)}) = '#{@root}' AND " <>
        "#{json("continuation_header")}->>5 = 'pending' AND #{timer_horizon()} IS NOT NULL"

  # PostgreSQL's JSON projection rejects escaped NUL anywhere in a document.
  # Only a fixed status or a numeric horizon is read from this scratch copy.
  defp json(column), do: "replace(#{column}, #{@escaped_nul})::json"

  defp lease_root?, do: "left(key, #{byte_size(@lease_root)}) = '#{@lease_root}'"

  defp index_ready(table, index), do: index_ready_sql("'#{table}'", "'#{index}'")

  defp index_ready_sql(table, index) do
    """
    EXISTS (
      SELECT 1 FROM pg_catalog.pg_index AS i
      JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
      WHERE i.indrelid = #{table}::regclass AND idx.relname = #{index}
        AND i.indisvalid AND i.indisready AND i.indnkeyatts = 3
        AND i.indexprs IS NOT NULL AND i.indpred IS NOT NULL
    )
    """
  end

  defp index_name(table), do: "exagent_recovery_v6_" <> suffix(table)
  defp timer_index(table), do: "exagent_timer_v7_" <> suffix(table)
  defp scope_function(table), do: "exagent_recovery_scope_v6_" <> suffix(table)

  defp suffix(table),
    do: :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
end
