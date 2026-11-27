if Code.ensure_loaded?(Ecto) do
  defmodule ExAgent.Tool.ResultStore.Postgres do
    @moduledoc stability: :candidate
    @moduledoc """
    PostgreSQL storage for offloaded tool results, using the host's Ecto Repo.

    **Stability — Candidate.**

        alias ExAgent.Tool.{OutputLimit, ResultStore.Postgres}
        handle = Postgres.new(MyApp.Repo, scope: "tenant-42")
        OutputLimit.new(offload: {Postgres, handle})

    A stable, host-selected scope corresponds to one ETS store. All writers for
    a scope should use the same limits. A write evicts the oldest entries across
    its runs until both quotas fit. Reads require the original scope, run and
    reference and never extend expiry. The database clock determines TTL.

    Create the table using `migration_sql/2` in a locked Ecto migration.
    Schedule `cleanup_expired/2` on the host to reclaim idle scopes. The adapter
    uses the host's pool at READ COMMITTED isolation and starts no processes.
    Reading one result materializes its full text for the caller.
    """
    @behaviour ExAgent.Tool.ResultStore
    alias ExAgent.{Options, Retention}

    @enforce_keys [:repo, :scope, :max_bytes, :max_entries, :ttl_ms]
    defstruct @enforce_keys
    @opaque t :: %__MODULE__{}
    @label "Tool.ResultStore.Postgres"
    @private_query [log: false, telemetry_event: nil]
    @max_bigint 9_223_372_036_854_775_807

    @doc """
    Build a handle for a required nonempty host `:scope`.
    Defaults are 8 MiB of content, 256 entries and a five-minute TTL.
    """
    @spec new(module(), keyword()) :: t()
    def new(repo, opts) do
      opts =
        Options.validate!(
          opts,
          @label,
          [:scope, max_bytes: 8_388_608, max_entries: 256, ttl_ms: 300_000],
          [:scope]
        )

      Options.check!(
        is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3) and
          function_exported?(repo, :transact, 2),
        @label,
        :repo,
        "a PostgreSQL Ecto Repo"
      )

      Options.check!(
        is_binary(opts[:scope]) and opts[:scope] != "",
        @label,
        :scope,
        "a nonempty binary"
      )

      for key <- [:max_entries, :max_bytes] do
        Options.check!(
          is_integer(opts[key]) and opts[key] in 1..@max_bigint,
          @label,
          key,
          "a positive bigint"
        )
      end

      Options.check!(
        is_integer(opts[:ttl_ms]) and opts[:ttl_ms] in 1..4_294_967_295,
        @label,
        :ttl_ms,
        "a timer interval in milliseconds"
      )

      %__MODULE__{
        repo: repo,
        scope: digest(opts[:scope]),
        max_entries: opts[:max_entries],
        max_bytes: opts[:max_bytes],
        ttl_ms: opts[:ttl_ms]
      }
    end

    @doc """
    Statements retained for existing host migrations. For new migrations use
    `ExAgent.Migration`. Rolling down deletes all stored results.
    """
    @spec migration_sql(:up | :down, keyword()) :: [String.t()]
    def migration_sql(:up, version: 1) do
      [
        """
        CREATE TABLE IF NOT EXISTS exagent_tool_results (
          id bigserial PRIMARY KEY,
          scope bytea NOT NULL, run bytea NOT NULL, ref bytea NOT NULL,
          body bytea NOT NULL, expires_at timestamptz NOT NULL,
          UNIQUE (scope, run, ref)
        )
        """,
        "CREATE INDEX IF NOT EXISTS exagent_tool_results_expiry ON exagent_tool_results (expires_at, id)"
      ]
    end

    def migration_sql(:down, version: 1), do: ["DROP TABLE IF EXISTS exagent_tool_results"]

    @impl true
    def put(%{max_bytes: max}, _run, _ref, text) when byte_size(text) > max,
      do: {:error, :too_large}

    def put(%__MODULE__{repo: repo, scope: scope} = store, run, ref, text) do
      insert = """
      INSERT INTO exagent_tool_results (scope, run, ref, body, expires_at)
      VALUES ($1, $2, $3, $4, statement_timestamp() + $5::bigint * interval '1 millisecond')
      ON CONFLICT (scope, run, ref) DO NOTHING
      """

      # Take the scope lock in a separate statement so admission sees the
      # preceding writer's commit. A repeatable snapshot cannot guarantee this.
      transaction = fn ->
        with {:ok, %{rows: [["read committed", _]]}} <-
               scope_lock(repo, scope),
             {:ok, %{num_rows: 1}} <-
               query(
                 repo,
                 insert,
                 [scope, digest(run), digest(ref), Retention.detach_binary(text), store.ttl_ms]
               ),
             {:ok, _} <- trim(store) do
          {:ok, :ok}
        else
          # These statements completed without modifying result rows. Report
          # admission failure outside transact/2 so a host can handle it.
          {:ok, %{num_rows: 0}} -> {:ok, :rejected}
          {:ok, %{rows: [[isolation, _]]}} when isolation != "read committed" -> {:ok, :rejected}
          _ -> {:error, :unavailable}
        end
      end

      case repo.transact(transaction, @private_query) do
        {:ok, :ok} -> :ok
        _ -> {:error, :unavailable}
      end
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end

    # Rank only metadata. PostgreSQL can read a bytea's octet length without
    # fetching its TOASTed contents. Expired entries never displace live ones.
    # Use the victim IDs as primary-key lookups. A DELETE ... USING ranked
    # can plan a hash join that scans the entire target table on every put.
    defp trim(store) do
      sql = """
      WITH ranked AS (
        SELECT id, expires_at <= statement_timestamp() AS expired,
               row_number() OVER newest AS entries, sum(octet_length(body)) OVER newest AS bytes
        FROM exagent_tool_results WHERE scope = $1
        WINDOW newest AS (ORDER BY (expires_at <= statement_timestamp()), id DESC)
      )
      DELETE FROM exagent_tool_results
      WHERE id = ANY (ARRAY(
        SELECT id FROM ranked WHERE expired OR entries > $2::bigint OR bytes > $3::bigint
      ))
      """

      query(store.repo, sql, [store.scope, store.max_entries, store.max_bytes])
    end

    @impl true
    def fetch(%__MODULE__{repo: repo, scope: scope}, run, ref) do
      sql = """
      SELECT body FROM exagent_tool_results
      WHERE scope = $1 AND run = $2 AND ref = $3 AND expires_at > statement_timestamp()
      """

      case query(repo, sql, [scope, digest(run), digest(ref)]) do
        {:ok, %{rows: [[body]]}} -> {:ok, Retention.detach_binary(body)}
        {:ok, %{rows: []}} -> {:error, :expired}
        _ -> {:error, :unavailable}
      end
    end

    @doc "Remove up to 1–1000 expired rows across the Repo's scopes, including abandoned scopes."
    @spec cleanup_expired(module(), pos_integer()) ::
            {:ok, non_neg_integer()} | {:error, :unavailable}
    def cleanup_expired(repo, limit \\ 100) do
      cleanup(repo, "expires_at <= statement_timestamp() ORDER BY expires_at, id", [], limit)
    end

    @doc "Remove up to 1–1000 results of a host-confirmed orphan run within this handle's scope."
    @spec delete_run(t(), String.t(), pos_integer()) ::
            {:ok, non_neg_integer()} | {:error, :unavailable}
    def delete_run(%__MODULE__{repo: repo, scope: scope}, run, limit \\ 100) do
      cleanup(repo, "scope = $2 AND run = $3 ORDER BY id", [scope, digest(run)], limit)
    end

    @impl true
    @doc false
    def erase_run(%__MODULE__{repo: repo, scope: scope}, run) do
      if repo.in_transaction?() do
        {:error, :transactional_erasure}
      else
        transaction = fn ->
          with {:ok, %{rows: [["read committed", _]]}} <- scope_lock(repo, scope),
               {:ok, _} <-
                 query(repo, "DELETE FROM exagent_tool_results WHERE scope = $1 AND run = $2", [
                   scope,
                   digest(run)
                 ]) do
            {:ok, :deleted}
          else
            _ -> {:error, :unavailable}
          end
        end

        case repo.transact(transaction, @private_query) do
          {:ok, :deleted} -> :deleted
          {:error, _} = error -> error
        end
      end
    end

    defp scope_lock(repo, <<lock::signed-64, _::binary>>) do
      query(
        repo,
        "SELECT current_setting('transaction_isolation'), pg_advisory_xact_lock($1::bigint)",
        [lock]
      )
    end

    defp cleanup(repo, where, params, limit) do
      Options.check!(is_integer(limit) and limit in 1..1000, @label, :limit, "1 to 1000 rows")

      sql = """
      WITH batch AS (
        SELECT id FROM exagent_tool_results WHERE #{where} LIMIT $1 FOR UPDATE SKIP LOCKED
      )
      DELETE FROM exagent_tool_results t USING batch WHERE t.id = batch.id
      """

      case query(repo, sql, [limit | params]) do
        {:ok, %{num_rows: n}} -> {:ok, n}
        _ -> {:error, :unavailable}
      end
    end

    defp query(repo, sql, params) do
      repo.query(sql, params, @private_query)
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end

    defp digest(key), do: :crypto.hash(:sha256, key)
  end
end
