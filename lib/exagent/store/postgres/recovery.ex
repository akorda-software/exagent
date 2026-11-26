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

  # The index holds the small lease rows and ready or uncertain root headers.
  # Both types use one ordered range per namespace. Journal bodies stay
  # outside the index.
  def scan(repo, table, namespace, limit, position, include_ready?, segments?, clock) do
    {at, root_key} = RecoveryIndex.start(position, include_ready?)
    key = if at >= 0, do: Leases.key(root_key), else: root_key
    scope = :crypto.hash(:sha256, Jason.encode!(namespace))

    sql = """
    WITH sample AS MATERIALIZED (SELECT #{clock} AS now, #{index_ready(table)} AS ready)
    SELECT sample.now, sample.ready, candidate.horizon, root.key, root.continuation_header
    FROM sample
    LEFT JOIN LATERAL (
      SELECT key, #{horizon()} AS horizon
      FROM #{table}
      WHERE sample.ready AND (#{indexed?()}) AND #{scope_function(table)}(key) = $1
        AND (#{horizon()}, key COLLATE "C") > ($2::bigint, $3::text COLLATE "C")
        AND #{horizon()} <= sample.now
      ORDER BY horizon, key COLLATE "C"
      LIMIT $4
    ) AS candidate ON true
    LEFT JOIN #{table} AS root ON root.key =
      CASE WHEN candidate.horizon >= 0 THEN substr(candidate.key, #{byte_size(@lease) + 1})
           ELSE candidate.key END
    ORDER BY candidate.horizon, candidate.key COLLATE "C"
    """

    case query(repo, sql, [scope, at, key, limit + 1]) do
      {:ok, %{rows: [[_, false, nil, nil, nil]]}} ->
        {:error, {:store_migration_required, 6}}

      {:ok, %{rows: [[now, true, nil, nil, nil]]}} ->
        RecoveryIndex.page([], namespace, limit, now, segments?)

      {:ok, %{rows: [[now, true, _, _, _] | _] = rows}} ->
        rows = Enum.map(rows, fn [^now, true, at, key, header] -> {at, key, header} end)
        RecoveryIndex.page(rows, namespace, limit, now, segments?)

      {:error, %{__struct__: Postgrex.Error, postgres: %{code: :undefined_function}}} ->
        {:error, {:store_migration_required, 6}}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_store_return}
    end
  end

  def check_schema(repo, table) do
    with {:ok, %{rows: [[true]]}} <- query(repo, "SELECT " <> index_ready(table), []),
         {:ok, %{rows: [[false]]}} <- query(repo, "SELECT EXISTS (#{missing_lease(table)})", []) do
      :ok
    else
      {:ok, _} -> {:error, {:store_migration_required, 6}}
      {:error, _} = error -> error
    end
  end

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

  defp query(repo, sql, params), do: repo.query(sql, params, log: false, telemetry_event: nil)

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

  # PostgreSQL's JSON projection rejects escaped NUL anywhere in a document.
  # Only a fixed status or a numeric horizon is read from this scratch copy.
  defp json(column), do: "replace(#{column}, #{@escaped_nul})::json"

  defp lease_root?, do: "left(key, #{byte_size(@lease_root)}) = '#{@lease_root}'"

  defp index_ready(table) do
    """
    EXISTS (
      SELECT 1 FROM pg_catalog.pg_index AS i
      JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
      WHERE i.indrelid = '#{table}'::regclass AND idx.relname = '#{index_name(table)}'
        AND i.indisvalid AND i.indisready AND i.indnkeyatts = 3
        AND i.indexprs IS NOT NULL AND i.indpred IS NOT NULL
    )
    """
  end

  defp index_name(table), do: "exagent_recovery_v6_" <> suffix(table)
  defp scope_function(table), do: "exagent_recovery_scope_v6_" <> suffix(table)

  defp suffix(table),
    do: :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
end
