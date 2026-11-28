if Code.ensure_loaded?(Oban) do
  defmodule ExAgent.Jobs.Durable.Storage do
    @moduledoc false
    alias ExAgent.Jobs.Durable.Schema

    @job_nonce Schema.nonce_expression()
    @retired_index Schema.retired_index()
    defdelegate migration_sql(), to: Schema

    @now "floor(extract(epoch from clock_timestamp()) * 1000)::bigint"

    @reclaimable """
    #{Schema.retired_filter()}
    AND expires_at <= floor(extract(epoch FROM statement_timestamp()) * 1000)::bigint
    """

    @retired_index_query """
    SELECT 1 FROM pg_catalog.pg_index
    JOIN pg_catalog.pg_class ON oid = indexrelid
    WHERE indrelid = 'exagent_jobs'::regclass AND relname = '#{@retired_index}'
      AND indisvalid AND indisready AND indpred IS NOT NULL
    """

    @sweep_probe """
    SELECT CASE WHEN EXISTS (#{@retired_index_query})
      THEN EXISTS (SELECT 1 FROM exagent_jobs WHERE #{@reclaimable})
    END
    """

    @purge """
    WITH retired AS MATERIALIZED (
      SELECT scope, id, expires_at FROM exagent_jobs WHERE #{@reclaimable}
      ORDER BY expires_at, scope COLLATE "C", id COLLATE "C" LIMIT $1 FOR UPDATE SKIP LOCKED
    ), advanced AS (
      UPDATE exagent_jobs
      SET expires_at = GREATEST(expires_at, (SELECT max(expires_at) FROM retired))
      WHERE scope = '' AND id = '' AND EXISTS (SELECT 1 FROM retired)
      RETURNING 1
    )
    DELETE FROM exagent_jobs AS jobs USING retired, advanced
    WHERE jobs.scope = retired.scope AND jobs.id = retired.id
    """

    @schema_check """
    WITH job_table AS (SELECT pg_catalog.to_regclass('exagent_jobs') AS oid),
    expected(name, type, required, default_expr) AS (
      VALUES
        ('scope', 'pg_catalog.text'::regtype, true, NULL::text),
        ('id', 'pg_catalog.text'::regtype, true, NULL),
        ('token', 'pg_catalog.text'::regtype, true, NULL),
        ('spec', 'pg_catalog.bytea'::regtype, true, NULL),
        ('expires_at', 'pg_catalog.int8'::regtype, true, NULL),
        ('phase', 'pg_catalog.text'::regtype, true, '''queued''::text'),
        ('starting_until', 'pg_catalog.int8'::regtype, false, NULL),
        ('held_revision', 'pg_catalog.int8'::regtype, false, NULL),
        ('notice', 'pg_catalog.text'::regtype, true, '''pending''::text'),
        ('result_export', 'pg_catalog.text'::regtype, false, NULL),
        ('delivery_diagnostic', 'pg_catalog.text'::regtype, false, NULL)
    )
    SELECT oid IS NOT NULL,
      NOT EXISTS (
        SELECT 1 FROM expected AS e
        LEFT JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = job_table.oid AND a.attname = e.name AND a.attnum > 0 AND NOT a.attisdropped
        LEFT JOIN pg_catalog.pg_attrdef AS d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE a.attnum IS NULL OR a.atttypid <> e.type OR a.attnotnull <> e.required
          OR pg_catalog.pg_get_expr(d.adbin, d.adrelid) IS DISTINCT FROM e.default_expr
      ) AND EXISTS (
        SELECT 1 FROM pg_catalog.pg_index
        WHERE indrelid = job_table.oid AND indisprimary AND indisvalid AND indnkeyatts = 2
          AND (
            SELECT array_agg(a.attname::text ORDER BY k.position)
            FROM pg_catalog.unnest(indkey) WITH ORDINALITY AS k(attnum, position)
            JOIN pg_catalog.pg_attribute AS a ON a.attrelid = indrelid AND a.attnum = k.attnum
          ) = ARRAY['scope', 'id']
      ) AND 2 = (
        SELECT count(*) FROM pg_catalog.pg_index
        JOIN pg_catalog.pg_class ON oid = indexrelid
        WHERE indrelid = job_table.oid AND indisvalid AND indisready
          AND (relname = 'exagent_jobs_scope_nonce'
            OR (relname = '#{@retired_index}' AND indpred IS NOT NULL))
      )
    FROM job_table
    """

    def check_schema(repo) do
      case query(%{repo: repo}, @schema_check, []) do
        {:ok, %{rows: [[true, true]]}} -> :ok
        {:ok, %{rows: [[false, _]]}} -> {:error, :missing_exagent_jobs_table}
        {:ok, %{rows: [[true, false]]}} -> {:error, :jobs_migration_required}
        {:error, _} = error -> error
      end
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end

    # Serialize bounded admissions for a dedicated worker and namespace across
    # collector restarts. The lock lasts through insertion of the Oban wake.
    def lock_scope(h) do
      with {:ok, _} <-
             query(h, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [h.scope]),
           do: :ok
    end

    def evaluation_reservation(h, nonce) do
      # Older collectors could admit the same evaluation with different
      # deadlines. Honor any export mark. Otherwise select the earliest expiry
      # consistently, even once it expires. A pruned receipt still owns its ID.
      sql = """
      SELECT id, expires_at, phase <> 'pruned' AND expires_at > #{@now},
             result_export IS NOT NULL AS export_reserved
      FROM exagent_jobs WHERE scope = $1 AND #{@job_nonce} = $2
      ORDER BY export_reserved DESC, expires_at, id LIMIT 1
      """

      case query(h, sql, [h.scope, nonce]) do
        {:ok, %{rows: [[_, _, _, true]]}} -> {:ok, :export_reserved}
        {:ok, %{rows: [[id, expires, true, false]]}} -> {:ok, {id, expires}}
        {:ok, %{rows: [[_, _, false, false]]}} -> {:error, :expired}
        {:ok, %{rows: []}} -> {:error, :not_found}
        error -> error
      end
    end

    def evaluation_ids(h, nonce) do
      sql = """
      SELECT id FROM exagent_jobs
      WHERE scope = $1 AND #{@job_nonce} = $2 AND phase <> 'pruned'
      ORDER BY expires_at, id LIMIT 101
      """

      with {:ok, %{rows: rows}} <- query(h, sql, [h.scope, nonce]),
           do: {:ok, Enum.map(rows, &hd/1)}
    end

    def insert(h, id, spec, expires) do
      sql = """
      INSERT INTO exagent_jobs (scope, id, token, spec, expires_at)
      SELECT $1, $2, $3, $4, $5 WHERE $5::bigint > GREATEST(#{@now}, $6::bigint)
      ON CONFLICT (scope, id) DO NOTHING
      RETURNING phase, starting_until, held_revision, notice
      """

      token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      with {:ok, floor} <- admission_floor(h, id),
           {:ok, result} <-
             query(h, sql, [h.scope, id, token, Jason.encode!(spec), expires, floor]) do
        case result.num_rows do
          1 ->
            {:ok, :new}

          0 ->
            case read(h, id) do
              {:ok, %{spec: ^spec}} -> {:ok, :existing}
              {:ok, _} -> {:error, :conflict}
              {:error, :not_found} -> {:error, :expired}
              error -> error
            end
        end
      end
    end

    def purge_retired(repo, limit) do
      h = %{repo: repo}

      case query(h, @sweep_probe, []) do
        {:ok, %{rows: [[true]]}} ->
          repo.transact(fn ->
            with {:ok, _} <- expiry_floor(h, "FOR UPDATE"),
                 {:ok, %{num_rows: count}} <- query(h, @purge, [limit]) do
              {:ok, count}
            end
          end)

        {:ok, %{rows: [[false]]}} ->
          {:ok, 0}

        {:ok, %{rows: [[nil]]}} ->
          {:error, :jobs_migration_required}

        {:error, _} = error ->
          error
      end
    end

    defp admission_floor(h, id) do
      if Schema.ordinary_id?(id), do: expiry_floor(h, "FOR SHARE"), else: {:ok, 0}
    end

    # Empty scope cannot denote a job. Its watermark serializes removal with
    # fresh admissions, including after a PostgreSQL clock rollback.
    defp expiry_floor(h, lock) do
      sql = "SELECT expires_at FROM exagent_jobs WHERE scope = '' AND id = '' #{lock}"

      case query(h, sql, []) do
        {:ok, %{rows: [[floor]]}} ->
          {:ok, floor}

        {:ok, %{rows: []}} ->
          create = """
          INSERT INTO exagent_jobs (scope, id, token, spec, expires_at, phase, notice)
          VALUES ('', '', '', ''::bytea, 0, 'expiry_floor', '')
          ON CONFLICT (scope, id) DO NOTHING
          """

          with {:ok, _} <- query(h, create, []),
               {:ok, %{rows: [[floor]]}} <- query(h, sql, []),
               do: {:ok, floor}

        {:error, _} = error ->
          error
      end
    end

    def read(h, id, lock \\ nil) do
      sql = """
      SELECT token, spec, phase, notice, expires_at, #{@now}, starting_until, held_revision, delivery_diagnostic
      FROM exagent_jobs WHERE scope = $1 AND id = $2 AND phase <> 'pruned'
      #{if lock == :lock, do: "FOR UPDATE"}
      """

      case query(h, sql, [h.scope, id]) do
        {:ok, %{rows: [[token, spec, phase, notice, expires, now, until, revision, diagnostic]]}} ->
          {:ok,
           %{
             id: id,
             token: token,
             spec: Jason.decode!(spec),
             phase: phase,
             notice: notice,
             expires: expires,
             now: now,
             starting_until: until,
             held_revision: revision,
             delivery_diagnostic: diagnostic
           }}

        {:ok, %{rows: []}} ->
          {:error, :not_found}

        error ->
          error
      end
    end

    def start(h, row, lease_ms) do
      update(
        h,
        row,
        "phase = 'started', starting_until = LEAST(expires_at, #{@now} + $4::bigint), delivery_diagnostic = NULL",
        "phase = 'queued' AND expires_at > #{@now}",
        [lease_ms]
      )
    end

    def block(h, row, diagnostic),
      do:
        update(h, row, "phase = 'blocked', delivery_diagnostic = $4", "phase = 'started'", [
          diagnostic
        ])

    def expire_start(h, row),
      do: update(h, row, "phase = 'expired'", "phase = 'started'", [])

    def hold(h, row, revision, diagnostic),
      do:
        update(
          h,
          row,
          "held_revision = $4, delivery_diagnostic = $5",
          "(held_revision IS NULL OR held_revision < $4)",
          [revision, diagnostic]
        )

    def note_delivery(h, row, diagnostic),
      do:
        update(
          h,
          row,
          "delivery_diagnostic = $4",
          "held_revision IS NULL AND phase IN ('queued', 'started')",
          [diagnostic]
        )

    def clear_hold(h, row),
      do:
        update(
          h,
          row,
          "held_revision = NULL, delivery_diagnostic = NULL",
          "held_revision IS NOT NULL OR delivery_diagnostic IS NOT NULL",
          []
        )

    def retire_start(h, row) do
      update(
        h,
        row,
        "phase = 'retired'",
        "phase IN ('started', 'blocked') AND starting_until <= #{@now}",
        []
      )
    end

    def notice(h, row, before, after_state) do
      update(h, row, "notice = $4", "notice = $5", [after_state, before])
    end

    def mark_result_export(h, id, before, after_state) do
      sql = """
      UPDATE exagent_jobs SET result_export = $4
      WHERE scope = $1 AND id = $2 AND phase <> 'pruned' AND result_export IS NOT DISTINCT FROM $3
      """

      with {:ok, %{num_rows: n}} <- query(h, sql, [h.scope, id, before, after_state]),
           do: {:ok, n}
    end

    def prune_expired(h, row) do
      update(
        h,
        row,
        "phase = 'pruned', spec = ''::bytea, token = '', starting_until = NULL, held_revision = NULL, delivery_diagnostic = NULL, notice = ''",
        "expires_at <= #{@now}",
        []
      )
    end

    def erase_admission(h, id, expires) do
      # Invalidate the job token together with its contents. An in-flight notice
      # must either acquire its send receipt first or observe this retirement.
      sql = """
      INSERT INTO exagent_jobs AS job (scope, id, token, spec, expires_at, phase, notice)
      VALUES ($1, $2, '', ''::bytea, $3, 'pruned', '')
      ON CONFLICT (scope, id) DO UPDATE
      SET phase = 'pruned', spec = ''::bytea, token = '', starting_until = NULL,
          held_revision = NULL, notice = '', result_export = NULL, delivery_diagnostic = NULL
      WHERE job.notice NOT IN ('sending', 'unconfirmed')
        AND job.result_export IS DISTINCT FROM 'sending'
      """

      case query(h, sql, [h.scope, id, expires]) do
        {:ok, %{num_rows: 1}} -> :deleted
        {:ok, %{num_rows: 0}} -> {:retained, :job_delivery_unconfirmed}
        {:error, _} = error -> error
      end
    end

    defp update(h, row, assignment, condition, args) do
      sql =
        "UPDATE exagent_jobs SET #{assignment} WHERE scope = $1 AND id = $2 AND token = $3 AND #{condition}"

      with {:ok, %{num_rows: n}} <- query(h, sql, [h.scope, row.id, row.token | args]),
           do: {:ok, n}
    end

    defp query(h, sql, args) do
      with :ok <- fixed_repo(h) do
        case h.repo.query(sql, args, log: false, telemetry_event: nil) do
          {:ok, _} = ok ->
            ok

          {:error, %{__struct__: Postgrex.Error, postgres: %{code: :undefined_table}}} ->
            {:error, :missing_exagent_jobs_table}

          {:error, %{__struct__: Postgrex.Error, postgres: %{code: code}}}
          when code in [:undefined_column, :invalid_column_reference, :datatype_mismatch] ->
            {:error, :jobs_migration_required}

          {:error, _} ->
            {:error, :unavailable}
        end
      end
    rescue
      DBConnection.ConnectionError -> {:error, :unavailable}
    end

    def fixed_repo(h) do
      if h.repo.get_dynamic_repo() == h.repo, do: :ok, else: {:error, :unavailable}
    end
  end
end
