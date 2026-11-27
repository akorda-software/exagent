defmodule ExAgent.Store.Postgres.Admissions do
  @moduledoc false

  alias ExAgent.Server.Admission

  @clock_sql "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"
  @migration_required {:error, {:store_migration_required, 5}}

  def migration_sql(:up, table) do
    [
      """
      ALTER TABLE #{table}
        ADD COLUMN IF NOT EXISTS admission_scope text REFERENCES #{table}(key) ON DELETE CASCADE,
        ADD COLUMN IF NOT EXISTS admission_expires_at bigint CHECK (
          (admission_scope IS NULL) = (admission_expires_at IS NULL)
          AND (admission_expires_at IS NULL OR admission_expires_at >= 0)
        )
      """,
      """
      CREATE INDEX IF NOT EXISTS #{expiry_index(table)}
      ON #{table} (admission_scope, admission_expires_at) WHERE admission_scope IS NOT NULL
      """
    ]
  end

  def migration_sql(:down, table) do
    prefix = Admission.watermark_prefix()

    [
      """
      DO $admissions$
      BEGIN
        LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE;
        IF EXISTS (
          SELECT 1 FROM #{table}
          WHERE admission_scope IS NOT NULL
            OR (key LIKE 'admission:%' AND left(data, #{byte_size(prefix)}) = '#{prefix}')
        ) THEN
          RAISE EXCEPTION 'Store migration 5 still holds admission data';
        END IF;
        ALTER TABLE #{table} DROP COLUMN admission_expires_at, DROP COLUMN admission_scope;
      END;
      $admissions$
      """
    ]
  end

  def check_schema(repo, table) do
    sql = """
    SELECT (
      SELECT count(*) = 2 FROM pg_catalog.pg_attribute
      WHERE attrelid = $1::text::regclass AND NOT attisdropped AND (
        (attname = 'admission_scope' AND atttypid = 'pg_catalog.text'::regtype)
        OR (attname = 'admission_expires_at' AND atttypid = 'pg_catalog.int8'::regtype)
      )
    ) AND EXISTS (
      SELECT 1 FROM pg_catalog.pg_index AS i
      JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
      WHERE i.indrelid = $1::text::regclass AND idx.relname = $2 AND i.indisvalid AND i.indisready
    ) AND EXISTS (
      SELECT 1 FROM pg_catalog.pg_constraint AS fk
      JOIN pg_catalog.pg_attribute AS source
        ON source.attrelid = fk.conrelid AND fk.conkey = ARRAY[source.attnum]
      JOIN pg_catalog.pg_attribute AS target
        ON target.attrelid = fk.confrelid AND fk.confkey = ARRAY[target.attnum]
      WHERE fk.conrelid = $1::text::regclass AND fk.confrelid = fk.conrelid
        AND fk.contype = 'f' AND fk.confdeltype = 'c' AND fk.convalidated
        AND source.attname = 'admission_scope' AND target.attname = 'key'
    )
    """

    case query(repo, sql, [table, expiry_index(table)]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> @migration_required
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp expiry_index(table) do
    suffix = table |> sha256() |> binary_part(0, 32)
    "exagent_admission_expiry_v5_" <> suffix
  end

  def lookup(repo, table, "admission:" <> scope = physical, {_, digest} = key) do
    sql = """
    SELECT root.data, receipt.data, receipt.admission_expires_at, #{@clock_sql}
    FROM (VALUES ($1::text, $2::text)) AS requested(scope, key)
    LEFT JOIN #{table} AS root ON root.key = requested.scope
    LEFT JOIN #{table} AS receipt ON receipt.key = requested.key
                                AND receipt.admission_scope = requested.scope
    """

    with {:ok, %{rows: [[bytes, stored, expires, now]]}} when is_integer(now) <-
           query(repo, sql, [physical, receipt_key(physical, digest)]),
         {:ok, layout} <- Admission.decode_state(bytes, scope) do
      case evaluate(layout, key, :lookup, now, stored, expires, nil) do
        {reply, :keep} -> reply
        {_, {:commit, _, _}} -> {:advance, now}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  # Called inside the Store transaction. The new receipt and its watermark
  # must become visible together, even when the operation reports expiry.
  def locked_action(
        repo,
        table,
        "admission:" <> scope = physical,
        {_, digest} = key,
        action,
        observed
      ) do
    with {:ok, bytes} <- lock_root(repo, table, physical, scope),
         {:ok, layout} <- Admission.decode_state(bytes, scope),
         {:ok, {stored, expires, now}} <- read_locked_target(repo, table, physical, digest) do
      group = Admission.approval_group(action)
      count_live = fn floor -> count_live(repo, table, physical, floor, group) end

      case evaluate(layout, key, action, max(now, observed), stored, expires, count_live) do
        {{:error, _} = error, :keep} ->
          error

        {reply, :keep} ->
          {:ok, reply}

        {reply, {:commit, floor, rows}} ->
          with :ok <- write(repo, table, physical, scope, floor, rows), do: {:ok, reply}
      end
    end
  end

  defp lock_root(repo, table, physical, scope) do
    sql = "SELECT data FROM #{table} WHERE key = $1 FOR UPDATE"

    case query(repo, sql, [physical]) do
      {:ok, %{rows: [[bytes]]}} ->
        {:ok, bytes}

      {:ok, %{rows: []}} ->
        insert = "INSERT INTO #{table} (key, data) VALUES ($1, $2) ON CONFLICT (key) DO NOTHING"

        with {:ok, _} <- query(repo, insert, [physical, Admission.encode_watermark(0, scope)]),
             {:ok, %{rows: [[bytes]]}} <- query(repo, sql, [physical]) do
          {:ok, bytes}
        else
          {:error, _} = error -> error
          _ -> {:error, :conflict}
        end

      {:error, _} = error ->
        error
    end
  end

  # A locked SELECT can see a newer root than its first MVCC snapshot. Read
  # the receipt in a fresh statement once the root lock is held.
  defp read_locked_target(repo, table, physical, digest) do
    sql = """
    SELECT receipt.data, receipt.admission_expires_at, #{@clock_sql}
    FROM (VALUES ($1::text, $2::text)) AS requested(scope, key)
    LEFT JOIN #{table} AS receipt ON receipt.key = requested.key
                                AND receipt.admission_scope = requested.scope
    """

    case query(repo, sql, [physical, receipt_key(physical, digest)]) do
      {:ok, %{rows: [[bytes, expires, now]]}} when is_integer(now) -> {:ok, {bytes, expires, now}}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp evaluate({:legacy, journal}, key, action, now, nil, nil, _) do
    case Admission.apply_action(journal, key, action, now) do
      {reply, ^journal} -> {reply, :keep}
      {reply, next} -> {reply, {:commit, next["floor"], Map.to_list(next["entries"])}}
    end
  end

  defp evaluate({:indexed, watermark}, {_, digest} = key, action, now, bytes, expires, count_live) do
    case Admission.decode_receipt(bytes, expires) do
      {:ok, row} ->
        case Admission.evaluate(key, action, now, watermark, row, count_live) do
          {reply, {:commit, floor, row}} ->
            {reply, {:commit, floor, if(row, do: [{digest, row}], else: [])}}

          unchanged ->
            unchanged
        end

      {:error, _} = error ->
        {error, :keep}
    end
  end

  defp evaluate(_, _, _, _, _, _, _), do: {{:error, :invalid_record}, :keep}

  defp count_live(repo, table, physical, floor, nil) do
    sql = "SELECT count(*) FROM #{table} WHERE admission_scope = $1 AND admission_expires_at > $2"

    case query(repo, sql, [physical, floor]) do
      {:ok, %{rows: [[count]]}} when is_integer(count) and count >= 0 -> {:ok, count}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp count_live(repo, table, physical, floor, group) do
    sql = """
    SELECT count(*), count(*) FILTER (WHERE data::json ->> 'run_id' = $3)
    FROM #{table}
    WHERE admission_scope = $1 AND admission_expires_at > $2
    """

    case query(repo, sql, [physical, floor, group]) do
      {:ok, %{rows: [[total, principal]]}} -> {:ok, {total, principal}}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp write(repo, table, physical, scope, floor, rows) do
    # The inserted or replaced rows expire strictly after the pruned range.
    sql = """
    WITH expired AS (
      DELETE FROM #{table} WHERE admission_scope = $1 AND admission_expires_at <= $3
    ), written AS (
      INSERT INTO #{table} AS receipt (key, data, admission_scope, admission_expires_at)
      SELECT incoming.key, incoming.data, $1, incoming.expires
      FROM unnest($4::text[], $5::text[], $6::bigint[]) AS incoming(key, data, expires)
      ON CONFLICT (key) DO UPDATE SET data = excluded.data, updated_at = clock_timestamp()
      WHERE receipt.admission_scope = excluded.admission_scope
        AND receipt.admission_expires_at = excluded.admission_expires_at
      RETURNING key
    )
    UPDATE #{table} SET data = $2, updated_at = clock_timestamp()
    WHERE key = $1 AND (SELECT count(*) FROM written) = cardinality($4)
    RETURNING key
    """

    {keys, bodies, expiries} =
      rows
      |> Enum.map(fn {digest, row} ->
        {receipt_key(physical, digest), Jason.encode!(row), row["expires"]}
      end)
      |> :lists.unzip3()

    params = [physical, Admission.encode_watermark(floor, scope), floor, keys, bodies, expiries]

    case query(repo, sql, params) do
      {:ok, %{rows: [[^physical]]}} -> :ok
      {:ok, _} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  defp receipt_key(physical, digest),
    do: "admission_receipt:" <> sha256(physical) <> ":" <> digest

  defp sha256(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp query(repo, sql, args) do
    case repo.query(sql, args, log: false, telemetry_event: nil) do
      {:error, %{postgres: %{code: :undefined_column}}} -> @migration_required
      result -> result
    end
  end
end
