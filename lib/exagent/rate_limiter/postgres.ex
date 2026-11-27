if Code.ensure_loaded?(Ecto) do
  defmodule ExAgent.RateLimiter.Postgres do
    @moduledoc stability: :stable
    @moduledoc """
    Shared provider admission on the host's PostgreSQL Ecto Repo.

    **Stability — Stable.**

        handle = ExAgent.RateLimiter.Postgres.new(MyApp.Repo, scope: "provider-account-1")

        {ExAgent.RateLimiter,
         name: MyApp.Quota,
         limits: %{"openai" => [rpm: 60, tpm: 100_000, concurrency: 4]},
         shared: [adapter: {ExAgent.RateLimiter.Postgres, handle}]}

    Apply `ExAgent.Migration` in a transactional host migration on the same search
    path. A confirmed missing quota schema returns
    `{:error, {:rate_limiter_migration_required, 1}}`. Use one stable scope per
    account with identical key granularity and limits on every replica.
    Start the Repo before accepting runs. The adapter uses the Repo's
    registered pool and READ COMMITTED transactions.

    PostgreSQL serializes each bucket and sets expiry using its own clock.
    An unsettled permit occupies concurrency until expiry and charges RPM
    and estimated TPM through one minute after expiry. A terminal releases
    concurrency and shortens the rolling charge to at most one minute from
    settlement. An explicitly unused permit releases all capacity. Retries
    of a settlement preserve the first report and its cooldown. Schedule
    `cleanup_expired/2` to remove expired evidence in bounded batches.
    """

    @behaviour ExAgent.RateLimiter.Adapter

    alias ExAgent.{CallTimeout, Options}
    alias ExAgent.RateLimiter.Adapter

    @enforce_keys [:repo, :scope]
    defstruct @enforce_keys
    @opaque t :: %__MODULE__{}
    @label "RateLimiter.Postgres"
    @schema_version 1
    @max_timer_ms 4_294_967_295
    @repair_bucket "''::bytea"
    @max_count 9_223_372_036_854_775_807
    @max_numeric_digits 131_072
    @private_query [log: false, telemetry_event: nil]
    @unavailable {:error, :rate_limiter_unavailable}
    @unconfirmed {:error, :result_unconfirmed}
    @migration_required {:error, {:rate_limiter_migration_required, @schema_version}}
    # A missing primary key surfaces as invalid_column_reference when the
    # single admission statement plans its ON CONFLICT clause.
    defguardp missing_schema(code)
              when code in [:undefined_table, :undefined_column, :invalid_column_reference]

    @doc "Builds a handle scoped to a nonempty provider account identifier."
    @spec new(module(), keyword()) :: t()
    def new(repo, opts) do
      opts = Options.validate!(opts, @label, [:scope], [:scope])

      Options.check!(
        is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3) and
          function_exported?(repo, :transact, 2) and function_exported?(repo, :in_transaction?, 0),
        @label,
        :repo,
        "a PostgreSQL Ecto Repo"
      )

      scope = opts[:scope]
      Options.check!(is_binary(scope) and scope != "", @label, :scope, "a nonempty binary")
      %__MODULE__{repo: repo, scope: :crypto.hash(:sha256, scope)}
    end

    @doc deprecated: "Use ExAgent.Migration for new migrations. Removal in 4.0."
    @doc """
    Statements retained for host migration `version: 1` and repair.
    For new installations use `ExAgent.Migration`. An unsupported version or
    direction raises `ArgumentError`. Reapply the up statements in a locked
    host migration to restore missing columns and indexes and the `settled`
    column's `NOT NULL DEFAULT false`. Surviving charges are retained, and
    missing data can extend quota waits conservatively.
    Down deletes all quota evidence.
    """
    @spec migration_sql(:up | :down, keyword()) :: [String.t()]
    def migration_sql(direction, opts) do
      label = "#{@label}.migration_sql"
      opts = Options.validate!(opts, label, [:version], [:version])
      Options.check!(opts[:version] === @schema_version, label, :version, "1")
      migration_statements(direction)
    end

    defp migration_statements(:up) do
      [
        """
        CREATE TABLE IF NOT EXISTS exagent_quota_attempts (
          bucket bytea NOT NULL,
          id bytea NOT NULL,
          expires_at timestamptz NOT NULL,
          charged_until timestamptz NOT NULL,
          retain_until timestamptz NOT NULL,
          estimated_tokens numeric NOT NULL,
          usage_tokens numeric,
          usage_quality text,
          settled boolean NOT NULL DEFAULT false,
          PRIMARY KEY (bucket, id)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS exagent_quota_cooldowns (
          bucket bytea PRIMARY KEY,
          until_at timestamptz NOT NULL
        )
        """,
        repair_columns_and_keys(),
        "CREATE INDEX IF NOT EXISTS exagent_quota_bucket ON exagent_quota_attempts (bucket, retain_until)",
        "CREATE INDEX IF NOT EXISTS exagent_quota_expiry ON exagent_quota_attempts (retain_until)",
        "CREATE INDEX IF NOT EXISTS exagent_quota_cooldown_expiry ON exagent_quota_cooldowns (until_at)"
      ]
    end

    defp migration_statements(:down),
      do: [
        "DROP TABLE IF EXISTS exagent_quota_cooldowns",
        "DROP TABLE IF EXISTS exagent_quota_attempts"
      ]

    defp migration_statements(_), do: raise(ArgumentError, "expected :up or :down for #{@label}")

    defp repair_columns_and_keys do
      """
      DO $quota$
      DECLARE
        attempts regclass := 'exagent_quota_attempts'::regclass;
        cooldowns regclass := 'exagent_quota_cooldowns'::regclass;
        attempt_columns name[] := ARRAY(
          SELECT attname FROM pg_catalog.pg_attribute
          WHERE attrelid = attempts AND attnum > 0 AND NOT attisdropped
        );
        cooldown_columns name[] := ARRAY(
          SELECT attname FROM pg_catalog.pg_attribute
          WHERE attrelid = cooldowns AND attnum > 0 AND NOT attisdropped
        );
        latest_expiry timestamptz := statement_timestamp() + interval '#{@max_timer_ms} milliseconds';
        lost_attempt_bucket_until timestamptz;
        lost_cooldown_bucket_until timestamptz;
      BEGIN
        ALTER TABLE exagent_quota_attempts
          ADD COLUMN IF NOT EXISTS bucket bytea,
          ADD COLUMN IF NOT EXISTS id bytea,
          ADD COLUMN IF NOT EXISTS expires_at timestamptz,
          ADD COLUMN IF NOT EXISTS charged_until timestamptz,
          ADD COLUMN IF NOT EXISTS retain_until timestamptz,
          ADD COLUMN IF NOT EXISTS estimated_tokens numeric,
          ADD COLUMN IF NOT EXISTS usage_tokens numeric,
          ADD COLUMN IF NOT EXISTS usage_quality text,
          ADD COLUMN IF NOT EXISTS settled boolean NOT NULL DEFAULT false;

        ALTER TABLE exagent_quota_cooldowns
          ADD COLUMN IF NOT EXISTS bucket bytea,
          ADD COLUMN IF NOT EXISTS until_at timestamptz;

        IF NOT attempt_columns @> ARRAY[
          'bucket', 'id', 'expires_at', 'charged_until', 'retain_until', 'estimated_tokens'
        ]::name[] THEN
          -- Row-local surrogate keys preserve rows whose original keys are lost.
          -- The tuple ID text is distinct within the table and shorter than a bucket hash.
          UPDATE exagent_quota_attempts
          SET bucket = coalesce(bucket, pg_catalog.convert_to(ctid::text, 'UTF8')),
              id = coalesce(id, pg_catalog.convert_to(ctid::text, 'UTF8')),
              expires_at = coalesce(expires_at, retain_until - interval '1 minute', latest_expiry),
              charged_until = coalesce(charged_until, retain_until,
                coalesce(expires_at, latest_expiry) + interval '1 minute'),
              retain_until = coalesce(retain_until, coalesce(expires_at, latest_expiry) + interval '1 minute'),
              estimated_tokens = coalesce(estimated_tokens, usage_tokens, 'NaN'::numeric)
          WHERE bucket IS NULL OR id IS NULL OR expires_at IS NULL OR charged_until IS NULL
            OR retain_until IS NULL OR estimated_tokens IS NULL;
        END IF;

        IF NOT cooldown_columns @> ARRAY['bucket', 'until_at']::name[] THEN
          UPDATE exagent_quota_cooldowns
          SET bucket = coalesce(bucket, pg_catalog.convert_to(ctid::text, 'UTF8')),
              until_at = coalesce(until_at, 'infinity'::timestamptz)
          WHERE bucket IS NULL OR until_at IS NULL;
        END IF;

        IF NOT 'usage_tokens'::name = ANY(attempt_columns) THEN
          -- A lost count can exceed its estimate. Keep TPM on hold through
          -- the charge window when reported usage may have been lost.
          UPDATE exagent_quota_attempts
          SET usage_tokens = 'NaN'::numeric
          WHERE charged_until > statement_timestamp() AND retain_until > statement_timestamp()
            AND usage_quality IS DISTINCT FROM 'unknown'
            AND (settled IS DISTINCT FROM false OR usage_quality IS NOT NULL
              OR NOT 'settled'::name = ANY(attempt_columns));
        END IF;

        IF EXISTS (
          SELECT 1 FROM pg_catalog.pg_attribute
          WHERE attrelid = attempts AND attname = 'settled' AND NOT attnotnull
        ) THEN
          UPDATE exagent_quota_attempts SET settled = false WHERE settled IS NULL;
        END IF;

        ALTER TABLE exagent_quota_attempts
          ALTER COLUMN bucket SET NOT NULL,
          ALTER COLUMN id SET NOT NULL,
          ALTER COLUMN expires_at SET NOT NULL,
          ALTER COLUMN charged_until SET NOT NULL,
          ALTER COLUMN retain_until SET NOT NULL,
          ALTER COLUMN estimated_tokens SET NOT NULL,
          ALTER COLUMN settled SET DEFAULT false,
          ALTER COLUMN settled SET NOT NULL;

        ALTER TABLE exagent_quota_cooldowns
          ALTER COLUMN bucket SET NOT NULL,
          ALTER COLUMN until_at SET NOT NULL;

        IF NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid = attempts AND contype = 'p'
        ) THEN
          ALTER TABLE exagent_quota_attempts ADD PRIMARY KEY (bucket, id);
        END IF;

        IF NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid = cooldowns AND contype = 'p'
        ) THEN
          ALTER TABLE exagent_quota_cooldowns ADD PRIMARY KEY (bucket);
        END IF;

        -- A lost bucket cannot be attributed to a provider account. The reserved
        -- empty key holds admission until the unattributed evidence expires.
        IF NOT 'bucket'::name = ANY(attempt_columns) THEN
          SELECT max(retain_until) INTO lost_attempt_bucket_until FROM exagent_quota_attempts;
        END IF;
        IF NOT 'bucket'::name = ANY(cooldown_columns) THEN
          SELECT max(until_at) INTO lost_cooldown_bucket_until FROM exagent_quota_cooldowns;
        END IF;

        INSERT INTO exagent_quota_cooldowns (bucket, until_at)
        SELECT #{@repair_bucket}, greatest(lost_attempt_bucket_until, lost_cooldown_bucket_until)
        WHERE greatest(lost_attempt_bucket_until, lost_cooldown_bucket_until) > statement_timestamp()
        ON CONFLICT (bucket) DO UPDATE
          SET until_at = greatest(exagent_quota_cooldowns.until_at, EXCLUDED.until_at);
      END;
      $quota$
      """
    end

    @schema_check """
    WITH quota_schema(relation, columns, indexes) AS (
      VALUES
        (pg_catalog.to_regclass('exagent_quota_attempts'),
         ARRAY['bucket', 'id', 'expires_at', 'charged_until', 'retain_until',
               'estimated_tokens', 'usage_tokens', 'usage_quality', 'settled']::pg_catalog.name[],
         ARRAY['exagent_quota_bucket', 'exagent_quota_expiry']::pg_catalog.name[]),
        (pg_catalog.to_regclass('exagent_quota_cooldowns'),
         ARRAY['bucket', 'until_at']::pg_catalog.name[],
         ARRAY['exagent_quota_cooldown_expiry']::pg_catalog.name[])
    )
    SELECT NOT EXISTS (
      SELECT 1 FROM quota_schema
      WHERE pg_catalog.cardinality(columns) <> (
        SELECT count(*) FROM pg_catalog.pg_attribute
        WHERE attrelid = relation AND attname = ANY(columns) AND attnum > 0 AND NOT attisdropped
          AND (attname <> 'settled' OR (attnotnull AND EXISTS (
            SELECT 1 FROM pg_catalog.pg_attrdef
            WHERE adrelid = attrelid AND adnum = attnum
              AND pg_catalog.pg_get_expr(adbin, adrelid) = 'false'
          )))
      )
      UNION ALL
      SELECT 1 FROM quota_schema WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_index WHERE indrelid = relation AND indisprimary
      )
      UNION ALL
      SELECT 1 FROM quota_schema CROSS JOIN LATERAL pg_catalog.unnest(indexes) AS idx(name)
      WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_index
        JOIN pg_catalog.pg_class ON oid = indexrelid
        WHERE indrelid = relation AND relname = idx.name
      )
    )
    """

    @admission """
    WITH stamp AS (SELECT clock_timestamp() AS at), occupancy AS (
      SELECT count(*) FILTER (WHERE NOT settled AND expires_at > at) AS active,
             min(expires_at) FILTER (WHERE NOT settled AND expires_at > at) AS next_slot,
             count(*) FILTER (WHERE charged_until > at) AS requests,
             min(charged_until) FILTER (WHERE charged_until > at) AS next_charge,
             coalesce(sum(coalesce(usage_tokens, estimated_tokens))
               FILTER (WHERE charged_until > at), 0) AS tokens
      FROM exagent_quota_attempts CROSS JOIN stamp
      WHERE bucket = $1 AND retain_until > at
    ), decision AS (
      SELECT (#{@schema_check}) AS schema_ready,
             CASE WHEN $7::text::numeric = -1 OR effective.until_at = 'infinity'::timestamptz THEN -1
                  ELSE greatest(
                    CASE WHEN active >= $5::bigint
                         THEN ceil(extract(epoch FROM next_slot - at) * 1000)::bigint ELSE 0 END,
                    CASE WHEN requests >= $6::bigint OR tokens > $7::text::numeric
                         THEN ceil(extract(epoch FROM next_charge - at) * 1000)::bigint ELSE 0 END,
                    CASE WHEN effective.until_at > at
                         THEN ceil(extract(epoch FROM effective.until_at - at) * 1000)::bigint ELSE 0 END
                  ) END AS wait_ms
      FROM stamp CROSS JOIN occupancy
      LEFT JOIN exagent_quota_cooldowns AS cooldown ON cooldown.bucket = $1
      LEFT JOIN exagent_quota_cooldowns AS repair ON repair.bucket = #{@repair_bucket}
      CROSS JOIN LATERAL (SELECT greatest(cooldown.until_at, repair.until_at) AS until_at) AS effective
    ), lease AS (
      SELECT clock_timestamp() + $3::bigint * interval '1 millisecond' AS expiry,
             $4::text AS estimated_tokens
      FROM decision WHERE schema_ready AND wait_ms = 0
    ), inserted AS (
      INSERT INTO exagent_quota_attempts
        (bucket, id, expires_at, charged_until, retain_until, estimated_tokens)
      SELECT $1, $2, expiry, expiry + interval '1 minute', expiry + interval '1 minute',
             estimated_tokens::numeric
      FROM lease ON CONFLICT (bucket, id) DO NOTHING
      RETURNING 1
    )
    SELECT schema_ready, wait_ms, EXISTS(SELECT 1 FROM inserted) FROM decision
    """

    @impl true
    def acquire(%__MODULE__{} = handle, request, timeout) do
      transaction(handle, request.key, timeout, @unavailable, fn repo, bucket, opts ->
        case repo.query(@admission, admission_params(bucket, request), opts) do
          {:ok, %{rows: [[true, 0, true]]}} ->
            {:ok, :ok}

          {:ok, %{rows: [[true, -1, false]]}} ->
            {:ok, {:deny, :infinity}}

          {:ok, %{rows: [[true, delay, false]]}} when is_integer(delay) and delay > 0 ->
            {:ok, {:deny, delay}}

          {:ok, %{rows: [[false, _, false]]}} ->
            @migration_required

          {:error, _} = error ->
            error

          _ ->
            @unavailable
        end
      end)
    end

    defp admission_params(bucket, request) do
      %{limits: limits, estimated_tokens: estimate} = request
      # Compare occupied TPM with the headroom after this estimate. A negative
      # headroom refuses the attempt even in an empty window.
      headroom = if limits[:tpm], do: max(-1, limits.tpm - estimate)

      [
        bucket,
        request.id,
        request.ttl_ms,
        if(headroom != -1, do: Integer.to_string(estimate)),
        count_limit(limits[:concurrency]),
        count_limit(limits[:rpm]),
        numeric_limit(headroom)
      ]
    end

    # Bounds above PostgreSQL's count and numeric ranges cannot be reached by
    # its occupancy aggregates. Pass NULL for those and for unlimited ceilings.
    defp count_limit(n) when is_integer(n) and n <= @max_count, do: n
    defp count_limit(_), do: nil

    defp numeric_limit(nil), do: nil

    defp numeric_limit(n) do
      digits = Integer.to_string(n)
      if byte_size(digits) <= @max_numeric_digits, do: digits
    end

    @impl true
    def settle(%__MODULE__{} = handle, key, id, outcome, timeout) do
      {unused?, tokens, quality, hint} = settlement(outcome)

      transaction(handle, key, timeout, @unconfirmed, fn repo, bucket, opts ->
        sql = """
        UPDATE exagent_quota_attempts SET settled = true, usage_tokens = ($4::text)::numeric,
          usage_quality = $5,
          charged_until = CASE WHEN $3::boolean THEN clock_timestamp()
            ELSE least(charged_until, clock_timestamp() + interval '1 minute') END
        WHERE bucket = $1 AND id = $2 AND NOT settled AND retain_until > clock_timestamp()
        """

        case repo.query(sql, [bucket, id, unused?, tokens, quality], opts) do
          {:ok, %{num_rows: 1}} when is_integer(hint) and hint > 0 ->
            cooldown(repo, bucket, hint, opts)

          {:ok, _} ->
            {:ok, :ok}

          error ->
            error
        end
      end)
    end

    defp settlement(:unused), do: {true, nil, nil, nil}
    defp settlement({:attempted, :unknown, hint}), do: {false, nil, "unknown", hint}

    defp settlement({:attempted, {quality, tokens}, hint}),
      do: {false, Integer.to_string(tokens), Atom.to_string(quality), hint}

    defp cooldown(repo, bucket, hint, opts) do
      sql = """
      INSERT INTO exagent_quota_cooldowns (bucket, until_at)
      VALUES ($1, CASE WHEN $2::bigint IS NULL THEN 'infinity'::timestamptz
        ELSE clock_timestamp() + $2::bigint * interval '1 millisecond' END)
      ON CONFLICT (bucket) DO UPDATE SET until_at =
        greatest(exagent_quota_cooldowns.until_at, EXCLUDED.until_at)
      """

      with {:ok, _} <- repo.query(sql, [bucket, if(hint <= @max_timer_ms, do: hint)], opts),
           do: {:ok, :ok}
    end

    @impl true
    def reset_cooldown(%__MODULE__{} = handle, key, timeout) do
      transaction(handle, key, timeout, @unconfirmed, fn repo, bucket, opts ->
        sql = "DELETE FROM exagent_quota_cooldowns WHERE bucket = $1"

        with :ok <- check_schema(repo, opts),
             {:ok, _} <- repo.query(sql, [bucket], opts),
             do: {:ok, :ok}
      end)
    end

    @doc "Removes up to `limit` expired attempts and `limit` expired cooldowns across the Repo."
    @spec cleanup_expired(module(), 1..1000) ::
            {:ok, non_neg_integer()} | {:error, :rate_limiter_unavailable}
    def cleanup_expired(repo, limit \\ 100) do
      Options.check!(limit in 1..1000, @label, :limit, "1 to 1000 rows")
      opts = query_opts(CallTimeout.default())

      with {:ok, attempts} <-
             delete_expired(
               repo,
               "exagent_quota_attempts",
               "retain_until",
               "bucket, id",
               limit,
               opts
             ),
           {:ok, cooldowns} <-
             delete_expired(repo, "exagent_quota_cooldowns", "until_at", "bucket", limit, opts) do
        {:ok, attempts + cooldowns}
      else
        _ -> @unavailable
      end
    end

    defp delete_expired(repo, table, expiry, key, limit, opts) do
      # All SQL identifiers are constants from cleanup_expired/2.
      sql = """
      WITH batch AS (
        SELECT #{key} FROM #{table} WHERE #{expiry} <= statement_timestamp()
        ORDER BY #{expiry}, #{key} LIMIT $1 FOR UPDATE SKIP LOCKED
      )
      DELETE FROM #{table} WHERE (#{key}) IN (SELECT #{key} FROM batch)
      """

      with {:ok, %{num_rows: count}} <- repo.query(sql, [limit], opts), do: {:ok, count}
    rescue
      _ -> @unavailable
    catch
      :exit, _ -> @unavailable
    end

    @doc false
    @spec check_schema(module()) ::
            :ok | {:error, :rate_limiter_unavailable | Adapter.migration_required()}
    def check_schema(repo), do: check_schema(repo, query_opts(CallTimeout.default()))

    defp check_schema(repo, opts) do
      case repo.query(@schema_check, [], opts) do
        {:ok, %{rows: [[true]]}} -> :ok
        {:ok, %{rows: [[false]]}} -> @migration_required
        _ -> @unavailable
      end
    rescue
      _ -> @unavailable
    catch
      :exit, _ -> @unavailable
    end

    defp transaction(%{repo: repo, scope: scope}, key, timeout, failure, operation) do
      bucket = :crypto.hash(:sha256, :erlang.term_to_binary({scope, key}, [:deterministic]))
      <<lock::signed-64, _::binary>> = bucket
      opts = query_opts(timeout)

      # A nested transaction could return a grant before commit. Take the lock
      # in its own statement so READ COMMITTED sees the preceding writer.
      if repo.in_transaction?() do
        @unavailable
      else
        case repo.transact(fn -> locked(repo, bucket, lock, opts, operation) end, opts) do
          {:ok, receipt} ->
            receipt

          @migration_required ->
            @migration_required

          {:error, :quota_statement_missing_schema} ->
            # A policy or trigger can reference an unrelated missing relation.
            # Confirm the quota schema in the catalogue after the rollback.
            if check_schema(repo, opts) == @migration_required,
              do: @migration_required,
              else: failure

          _ ->
            failure
        end
      end
    rescue
      _ -> failure
    catch
      :exit, _ -> failure
    end

    defp locked(repo, bucket, lock, opts, operation) do
      sql = "SELECT current_setting('transaction_isolation'), pg_advisory_xact_lock($1::bigint)"

      case repo.query(sql, [lock], opts) do
        {:ok, %{rows: [["read committed", _]]}} ->
          case operation.(repo, bucket, opts) do
            {:error, %{__struct__: Postgrex.Error, postgres: %{code: code}}}
            when missing_schema(code) ->
              {:error, :quota_statement_missing_schema}

            receipt ->
              receipt
          end

        _ ->
          @unavailable
      end
    end

    defp query_opts(timeout),
      do: [deadline: System.monotonic_time(:millisecond) + timeout] ++ @private_query
  end
end
