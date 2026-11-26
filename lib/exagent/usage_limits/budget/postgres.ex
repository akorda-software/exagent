if Code.ensure_loaded?(Ecto) do
  defmodule ExAgent.UsageLimits.Budget.Postgres do
    @moduledoc stability: :candidate
    @moduledoc """
    A shared spend account on the host's PostgreSQL Ecto Repo.

    **Stability — Candidate.**

    Apply `migration_sql/1` on the Repo's search path. Construct a handle per
    tenant with the same initial ceiling and window length across replicas.
    The first reservation binds the policy for that account. A handle with
    different limits cannot reserve. PostgreSQL's clock determines fixed
    windows aligned to the Unix epoch.

    A settled charge counts in the window in which it was reserved. Pending
    holds count in every window until evidence closes them. An empty window
    can therefore still refuse requests with `:unknown` for the wait.
    Use `pending/2` to locate holds and `ExAgent.UsageLimits.Budget.reconcile/3`
    to apply verified amounts. The schema retains closed receipts for
    idempotence. A host retention policy may purge old closed rows, ending
    that guarantee for the purged IDs.
    """

    @behaviour ExAgent.UsageLimits.Budget.Adapter

    import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
    alias ExAgent.{CallTimeout, Options}
    alias ExAgent.UsageLimits.Budget
    alias Budget.Adapter

    @label "UsageLimits.Budget.Postgres"
    @unavailable {:error, :spend_budget_unavailable}
    @unconfirmed {:error, :result_unconfirmed}
    @missing {:error, :budget_reservation_not_found}
    @conflict {:error, :budget_settlement_conflict}

    @enforce_keys [:repo, :scope, :limit, :window]
    defstruct @enforce_keys
    @opaque t :: %__MODULE__{}

    @typedoc "A pending reservation. Timestamps are Unix milliseconds."
    @type pending :: %{
            id: String.t(),
            request_id: String.t(),
            held_microcents: pos_integer(),
            reserved_at: non_neg_integer()
          }

    @doc "Builds a scoped handle with a positive limit and a fixed window in milliseconds."
    @spec new(module(), keyword()) :: t()
    def new(repo, opts) do
      keys = [:scope, :limit_microcents, :window_ms]
      opts = Options.validate!(opts, @label, keys, keys)

      Options.check!(
        is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3) and
          function_exported?(repo, :transact, 2) and function_exported?(repo, :in_transaction?, 0),
        @label,
        :repo,
        "a PostgreSQL Ecto Repo"
      )

      scope = opts[:scope]
      limit = opts[:limit_microcents]
      window = opts[:window_ms]
      Options.check!(is_binary(scope) and scope != "", @label, :scope, "a nonempty binary")

      Options.check!(
        Budget.amount?(limit) and limit > 0,
        @label,
        :limit_microcents,
        "a positive signed 64-bit integer"
      )

      Options.check!(
        Budget.amount?(window) and window > 0,
        @label,
        :window_ms,
        "a positive signed 64-bit integer"
      )

      %__MODULE__{
        repo: repo,
        scope: :crypto.hash(:sha256, ["exagent.spend_budget:", scope]),
        limit: limit,
        window: window
      }
    end

    @doc "Statements for the version 1 host migration. Down deletes every spend receipt."
    @spec migration_sql(:up | :down) :: [String.t()]
    def migration_sql(:up) do
      [
        """
        CREATE TABLE IF NOT EXISTS exagent_spend_budget_accounts (
          scope bytea PRIMARY KEY,
          limit_microcents bigint NOT NULL CHECK (limit_microcents > 0),
          window_ms bigint NOT NULL CHECK (window_ms > 0)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS exagent_spend_budget_reservations (
          scope bytea NOT NULL REFERENCES exagent_spend_budget_accounts (scope),
          id text NOT NULL,
          request_id text NOT NULL,
          reserved_at bigint NOT NULL,
          window_start bigint NOT NULL,
          held_microcents bigint NOT NULL CHECK (held_microcents > 0),
          charged_microcents bigint CHECK (charged_microcents >= 0),
          PRIMARY KEY (scope, id)
        )
        """,
        """
        CREATE INDEX IF NOT EXISTS exagent_spend_budget_pending
          ON exagent_spend_budget_reservations (scope, id) WHERE charged_microcents IS NULL
        """,
        """
        CREATE INDEX IF NOT EXISTS exagent_spend_budget_window
          ON exagent_spend_budget_reservations (scope, window_start)
          WHERE charged_microcents IS NOT NULL
        """
      ]
    end

    def migration_sql(:down),
      do: [
        "DROP TABLE IF EXISTS exagent_spend_budget_reservations",
        "DROP TABLE IF EXISTS exagent_spend_budget_accounts"
      ]

    def migration_sql(_), do: raise(ArgumentError, "expected :up or :down for #{@label}")

    @doc """
    Lists pending reservations by ID within this account. Options include
    `:limit` (1–1,000, default 100), `:after` (the last page's final ID) and
    `:timeout` (5,000 ms by default). An empty list means this page has no
    pending reservations. The host authorizes account selection.
    """
    @spec pending(t(), keyword()) :: {:ok, [pending()]} | {:error, :spend_budget_unavailable}
    def pending(%__MODULE__{repo: repo, scope: scope}, opts \\ []) do
      label = "#{@label}.pending"

      opts =
        Options.validate!(opts, label, limit: 100, after: nil, timeout: CallTimeout.default())

      Options.check!(opts[:limit] in 1..1_000, label, :limit, "an integer from 1 to 1,000")

      Options.check!(
        is_nil(opts[:after]) or Budget.id?(opts[:after]),
        label,
        :after,
        "a reservation ID"
      )

      Options.check!(
        is_finite_timeout(opts[:timeout]) and opts[:timeout] > 0,
        label,
        :timeout,
        "a positive timer interval"
      )

      query_pending(repo, scope, opts)
    end

    defp query_pending(repo, scope, opts) do
      sql = """
      SELECT id, request_id, held_microcents, reserved_at
      FROM exagent_spend_budget_reservations
      WHERE scope = $1 AND charged_microcents IS NULL AND id > $2
      ORDER BY id LIMIT $3
      """

      case repo.query(sql, [scope, opts[:after] || "", opts[:limit]], query_opts(opts[:timeout])) do
        {:ok, %{rows: rows}} ->
          {:ok,
           Enum.map(rows, fn [id, request, held, reserved_at] ->
             %{id: id, request_id: request, held_microcents: held, reserved_at: reserved_at}
           end)}

        _ ->
          @unavailable
      end
    rescue
      _ -> @unavailable
    catch
      :exit, _ -> @unavailable
    end

    @impl true
    @spec reserve(t(), Adapter.request(), pos_integer()) ::
            :ok
            | {:deny, pos_integer() | :infinity | :unknown}
            | {:error, :spend_budget_unavailable}
    def reserve(
          %__MODULE__{} = ledger,
          %{id: id, request_id: request_id, amount: amount},
          timeout
        )
        when is_finite_timeout(timeout) and timeout > 0 do
      if Budget.id?(id) and Budget.id?(request_id) and Budget.amount?(amount) and amount > 0 do
        transaction(ledger, timeout, @unavailable, fn opts ->
          with :ok <- bind_account(ledger, opts) do
            reserve_amount(ledger, id, request_id, amount, opts)
          end
        end)
      else
        @unavailable
      end
    end

    def reserve(_, _, _), do: @unavailable

    defp bind_account(ledger, opts) do
      sql = """
      WITH created AS (
        INSERT INTO exagent_spend_budget_accounts (scope, limit_microcents, window_ms)
        VALUES ($1, $2, $3) ON CONFLICT (scope) DO NOTHING RETURNING scope
      )
      SELECT scope FROM created
      UNION ALL
      SELECT scope FROM exagent_spend_budget_accounts
      WHERE scope = $1 AND limit_microcents = $2 AND window_ms = $3
      """

      case ledger.repo.query(sql, [ledger.scope, ledger.limit, ledger.window], opts) do
        {:ok, %{rows: [[_scope]]}} -> :ok
        _ -> @unavailable
      end
    end

    defp reserve_amount(ledger, id, request_id, amount, opts) do
      sql = """
      WITH instant AS MATERIALIZED (
        SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint AS now_ms
      ), bucket AS (
        SELECT now_ms, now_ms / $4::bigint * $4::bigint AS start_ms FROM instant
      ), totals AS (
        SELECT now_ms, start_ms,
          coalesce((
            SELECT sum(held_microcents) FROM exagent_spend_budget_reservations
            WHERE scope = $1 AND charged_microcents IS NULL
          ), 0) + $5::bigint AS held_with_quote,
          coalesce((
            SELECT sum(charged_microcents) FROM exagent_spend_budget_reservations
            WHERE scope = $1 AND window_start = start_ms AND charged_microcents IS NOT NULL
          ), 0) AS charged
        FROM bucket
      ), admitted AS (
        INSERT INTO exagent_spend_budget_reservations
          (scope, id, request_id, reserved_at, window_start, held_microcents)
        SELECT $1, $2, $3, now_ms, start_ms, $5 FROM totals
        WHERE held_with_quote + charged <= $6::bigint
        ON CONFLICT (scope, id) DO NOTHING RETURNING id
      )
      SELECT
        CASE
          WHEN EXISTS (SELECT 1 FROM admitted) THEN 'reserved'
          WHEN EXISTS (
            SELECT 1 FROM exagent_spend_budget_reservations WHERE scope = $1 AND id = $2
          ) THEN 'duplicate'
          WHEN $5 > $6 THEN 'impossible'
          WHEN held_with_quote > $6 THEN 'unknown'
          ELSE 'renewal'
        END,
        $4 - (now_ms - start_ms)
      FROM totals
      """

      case ledger.repo.query(
             sql,
             [ledger.scope, id, request_id, ledger.window, amount, ledger.limit],
             opts
           ) do
        {:ok, %{rows: [["reserved", _]]}} -> {:ok, :ok}
        {:ok, %{rows: [["impossible", _]]}} -> {:ok, {:deny, :infinity}}
        {:ok, %{rows: [["unknown", _]]}} -> {:ok, {:deny, :unknown}}
        {:ok, %{rows: [["renewal", delay]]}} -> {:ok, {:deny, delay}}
        _ -> @unavailable
      end
    end

    @impl true
    @spec settle(t(), String.t(), Adapter.settlement(), pos_integer()) ::
            :ok | {:error, Adapter.settlement_error()}
    def settle(%__MODULE__{} = ledger, id, outcome, timeout)
        when is_finite_timeout(timeout) and timeout > 0 do
      if Budget.id?(id) and settlement?(outcome) do
        transaction(ledger, timeout, @unconfirmed, fn opts ->
          settle_amount(ledger, id, outcome, opts)
        end)
      else
        @unavailable
      end
    end

    def settle(_, _, _, _), do: @unavailable

    defp settlement?(:unused), do: true
    defp settlement?({tag, amount}) when tag in [:priced, :partial], do: Budget.amount?(amount)
    defp settlement?(_), do: false

    defp settle_amount(ledger, id, :unused, opts),
      do: settle_amount(ledger, id, {:priced, 0}, opts)

    defp settle_amount(ledger, id, {:priced, amount}, opts) do
      sql = """
      UPDATE exagent_spend_budget_reservations
      SET charged_microcents = coalesce(charged_microcents, $3)
      WHERE scope = $1 AND id = $2
      RETURNING charged_microcents
      """

      case ledger.repo.query(sql, [ledger.scope, id, amount], opts) do
        {:ok, %{rows: [[^amount]]}} -> {:ok, :ok}
        {:ok, %{rows: [[_]]}} -> {:ok, @conflict}
        {:ok, %{rows: []}} -> {:ok, @missing}
        _ -> @unconfirmed
      end
    end

    defp settle_amount(ledger, id, {:partial, amount}, opts) do
      sql = """
      UPDATE exagent_spend_budget_reservations
      SET held_microcents = CASE
        WHEN charged_microcents IS NULL THEN greatest(held_microcents, $3)
        ELSE held_microcents
      END
      WHERE scope = $1 AND id = $2
      """

      case ledger.repo.query(sql, [ledger.scope, id, amount], opts) do
        {:ok, %{num_rows: 1}} -> {:ok, :ok}
        {:ok, %{num_rows: 0}} -> {:ok, @missing}
        _ -> @unconfirmed
      end
    end

    defp transaction(
           %{repo: repo, scope: <<lock::signed-64, _::binary>>},
           timeout,
           failure,
           operation
         ) do
      opts = query_opts(timeout)
      sql = "SELECT current_setting('transaction_isolation'), pg_advisory_xact_lock($1::bigint)"

      # Take the lock in a separate statement. The READ COMMITTED snapshot
      # for the balance query must follow the preceding writer's commit.
      unless repo.in_transaction?() do
        case repo.transact(
               fn ->
                 case repo.query(sql, [lock], opts) do
                   {:ok, %{rows: [["read committed", _]]}} -> operation.(opts)
                   _ -> failure
                 end
               end,
               opts
             ) do
          {:ok, receipt} -> receipt
          _ -> failure
        end
      else
        failure
      end
    rescue
      _ -> failure
    catch
      :exit, _ -> failure
    end

    defp query_opts(timeout),
      do: [deadline: CallTimeout.deadline(timeout), log: false, telemetry_event: nil]
  end
end
