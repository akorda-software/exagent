if Code.ensure_loaded?(Ecto) do
  defmodule ExAgent.UsageLimits.Budget.Postgres do
    @moduledoc stability: :stable, api_struct: :internal
    @moduledoc """
    A shared spend account on the host's PostgreSQL Ecto Repo.

    **Stability — Stable.**

    Apply version 1 of `ExAgent.Migration` on the Repo's search path. Construct
    a handle per tenant with the same initial ceiling in cents and window length
    across replicas. The ceiling rounds down to a whole microcent.
    The first reservation binds the policy for that account. Use
    `update_limits/2` to change the ceiling. A handle with a different policy
    receives `:spend_budget_policy_mismatch` during admission. PostgreSQL's
    clock determines fixed windows aligned to the Unix epoch.

    A settled charge counts in the window in which it was reserved. Pending
    holds count in every window until evidence closes them. An empty window
    can therefore still refuse requests with `:unknown` for the wait.
    A settlement that fits its hold only locks the receipt row. Reservations
    and settlements that can increase the balance use the account lock.
    Within each VM, Budget writes queue before checking out a connection.
    A caller that already holds a checkout bypasses that queue, as do
    SQL Sandbox Repos, whose ownership can outlive Budget's transaction.
    Writes inside an explicit Repo transaction return an error immediately.
    Budget needs its own commit to acknowledge a write.
    A separate Budget Repo can also isolate ledger traffic from the C7 Store.

    Use `statement/2` to read receipts, `pending/2` to locate holds and
    `ExAgent.UsageLimits.Budget.reconcile/3` to apply verified amounts.
    The schema retains closed receipts for idempotence. A host retention policy
    may purge old closed rows, ending that guarantee for the purged IDs.

    Set the candidate `:thresholds` option to distinct whole percentages such as `[80, 100]` on
    each replica. After a confirmed positive charge, a background query can
    emit a threshold event for that charge's original window. It claims each
    reached threshold once in PostgreSQL, so replicas cannot emit duplicates.
    Delivery is best effort if the query or VM fails. Thresholds default to
    an empty list.
    """

    @behaviour ExAgent.UsageLimits.Budget.Adapter

    import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
    alias ExAgent.{CallTimeout, Options}
    alias ExAgent.UsageLimits.Budget
    alias ExAgent.UsageLimits.Money
    alias Budget.Adapter
    alias __MODULE__.Admission

    @label "UsageLimits.Budget.Postgres"
    @new_required [:scope, :limit_cents, :window_ms]
    @new_options @new_required ++ [thresholds: []]
    @update_options [:limit_cents, timeout: CallTimeout.default()]
    @page_options [limit: 100, after: nil, timeout: CallTimeout.default()]
    @unavailable {:error, {:accounting_unavailable, "cost", :budget_unavailable}}
    @unconfirmed {:error, :result_unconfirmed}
    @missing {:error, :budget_reservation_not_found}
    @conflict {:error, :budget_settlement_conflict}
    @policy_mismatch {:error, :spend_budget_policy_mismatch}
    @missing_account {:error, :budget_account_not_found}

    @enforce_keys [:repo, :scope, :limit, :window]
    defstruct @enforce_keys ++ [thresholds: []]
    @opaque t :: %__MODULE__{}

    @typedoc "A pending reservation. Timestamps are Unix milliseconds."
    @type pending :: %{
            id: String.t(),
            request_id: String.t(),
            held_cents: Budget.cents(),
            reserved_at: non_neg_integer()
          }

    @typedoc candidate_fields: [:labels]
    @typedoc "An open or closed receipt with its original window and candidate admission labels."
    @type entry :: %{
            id: String.t(),
            request_id: String.t(),
            reserved_at: non_neg_integer(),
            window_start: non_neg_integer(),
            held_cents: Budget.cents(),
            charged_cents: Budget.cents() | nil,
            labels: Adapter.labels()
          }

    @doc validated_options: {@new_options, @new_required}, candidate_options: [:thresholds]
    @doc "Builds a scoped handle with a positive limit and a fixed window in milliseconds."
    @spec new(module(), keyword()) :: t()
    def new(repo, opts) do
      opts = Options.validate!(opts, @label, @new_options, @new_required)

      Options.check!(
        is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3) and
          function_exported?(repo, :transact, 2) and function_exported?(repo, :in_transaction?, 0),
        @label,
        :repo,
        "a PostgreSQL Ecto Repo"
      )

      scope = opts[:scope]
      limit = Budget.limit!(opts[:limit_cents], @label)
      window = Budget.window!(opts[:window_ms], @label)
      Options.check!(is_binary(scope) and scope != "", @label, :scope, "a nonempty binary")

      %__MODULE__{
        repo: repo,
        scope: :crypto.hash(:sha256, ["exagent.spend_budget:", scope]),
        limit: limit,
        window: window,
        thresholds: Budget.thresholds!(opts[:thresholds], @label)
      }
    end

    @doc false
    def in_transaction?(%__MODULE__{repo: repo}), do: repo.in_transaction?()
    def in_transaction?(_), do: false

    @doc validated_options: {@update_options, [:limit_cents]}
    @doc """
    Update the ceiling of an existing account. The host authorizes the plan
    change and passes `:limit_cents` and optionally `:timeout` (5,000 ms by
    default). Returns a handle with the new policy. Use it for new admissions.

    The account lock serializes this operation with reservations. Charges and
    open holds continue to count in the existing billing window. Older handles
    can settle existing holds. The update compares the old policy in the
    handle with the active policy. If the desired policy is already active,
    the update succeeds, including after a lost acknowledgement.
    """
    @spec update_limits(t(), keyword()) ::
            {:ok, t()}
            | {:error,
               :budget_account_not_found | :spend_budget_policy_mismatch | :result_unconfirmed}
    def update_limits(%__MODULE__{} = ledger, opts) do
      label = "#{@label}.update_limits"

      opts = Options.validate!(opts, label, @update_options, [:limit_cents])

      limit = Budget.limit!(opts[:limit_cents], label)
      timeout = opts[:timeout]

      Options.check!(
        is_finite_timeout(timeout) and timeout > 0,
        label,
        :timeout,
        "a positive timer interval"
      )

      query_opts = query_opts(timeout)

      transaction(ledger, query_opts, @unconfirmed, fn ->
        update_ceiling(ledger, limit, query_opts)
      end)
    end

    defp update_ceiling(ledger, limit, opts) do
      sql = """
      WITH account AS MATERIALIZED (
        SELECT limit_microcents, window_ms FROM exagent_spend_budget_accounts WHERE scope = $1
      ), updated AS (
        UPDATE exagent_spend_budget_accounts
        SET limit_microcents = $3
        WHERE scope = $1 AND limit_microcents = $2 AND window_ms = $4 AND limit_microcents <> $3
        RETURNING scope
      )
      SELECT CASE
        WHEN EXISTS (SELECT 1 FROM updated) OR (limit_microcents = $3 AND window_ms = $4)
          THEN 'active'
        ELSE 'policy_mismatch'
      END FROM account
      """

      case ledger.repo.query(sql, [ledger.scope, ledger.limit, limit, ledger.window], opts) do
        {:ok, %{rows: [["active"]]}} -> {:ok, {:ok, %{ledger | limit: limit}}}
        {:ok, %{rows: [["policy_mismatch"]]}} -> {:ok, @policy_mismatch}
        {:ok, %{rows: []}} -> {:ok, @missing_account}
        _ -> @unconfirmed
      end
    end

    @doc false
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
        """,
        "ALTER TABLE exagent_spend_budget_reservations ADD COLUMN labels jsonb",
        """
        CREATE TABLE exagent_spend_budget_thresholds (
          scope bytea NOT NULL REFERENCES exagent_spend_budget_accounts (scope),
          window_start bigint NOT NULL,
          threshold smallint NOT NULL CHECK (threshold BETWEEN 1 AND 100),
          PRIMARY KEY (scope, window_start, threshold)
        )
        """
      ]
    end

    def migration_sql(:down),
      do: [
        "DROP TABLE IF EXISTS exagent_spend_budget_thresholds",
        "DROP TABLE IF EXISTS exagent_spend_budget_reservations",
        "DROP TABLE IF EXISTS exagent_spend_budget_accounts"
      ]

    def migration_sql(_), do: raise(ArgumentError, "expected :up or :down for #{@label}")

    @impl true
    def balance(%__MODULE__{} = ledger, timeout)
        when is_finite_timeout(timeout) and timeout > 0 do
      sql = """
      WITH policy AS (
        SELECT
          coalesce(a.limit_microcents, $2::bigint) AS ceiling,
          coalesce(a.window_ms, $3::bigint) AS window_ms
        FROM (VALUES ($1::bytea)) AS requested(scope)
        LEFT JOIN exagent_spend_budget_accounts a USING (scope)
      ), instant AS MATERIALIZED (
        SELECT ceiling, window_ms, floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint AS now_ms
        FROM policy
      ), bucket AS (
        SELECT ceiling, now_ms / window_ms * window_ms AS start_ms FROM instant
      )
      SELECT start_ms, ceiling,
        coalesce((
          SELECT sum(charged_microcents) FROM exagent_spend_budget_reservations
          WHERE scope = $1 AND window_start = start_ms AND charged_microcents IS NOT NULL
        ), 0),
        coalesce((
          SELECT sum(held_microcents) FROM exagent_spend_budget_reservations
          WHERE scope = $1 AND charged_microcents IS NULL
        ), 0)
      FROM bucket
      """

      case read_rows(ledger.repo, sql, [ledger.scope, ledger.limit, ledger.window], timeout) do
        {:ok, [[start, limit, charged, held]]} ->
          {:ok,
           Budget.balance_snapshot(
             start,
             limit,
             Decimal.to_integer(charged),
             Decimal.to_integer(held)
           )}

        _ ->
          @unavailable
      end
    end

    def balance(_, _), do: @unavailable

    @doc validated_options: {@page_options, []}
    @doc """
    Lists this account's open and closed receipts in ascending reservation ID
    order. Pass the returned `:cursor` as `:after` for the next page. The
    cursor is the last reservation ID, or nil when there are no more items. Options
    include `:limit` (1–1,000, default 100) and `:timeout` (default 5,000 ms).
    Each page reflects committed rows when it is read.

    Amounts are in cents. `held_cents` records the latest hold, including on
    a closed row. Only open rows (with `charged_cents: nil`) still hold that
    amount against the account. The candidate `:labels` field is empty on
    rows without attribution.
    Window starts and reservation timestamps are Unix milliseconds.
    The caller authorizes account selection.
    """
    @spec statement(t(), keyword()) ::
            {:ok, %{items: [entry()], cursor: String.t() | nil}} | {:error, Budget.unavailable()}
    def statement(%__MODULE__{repo: repo, scope: scope}, opts) do
      opts = page_opts!(opts, "#{@label}.statement")

      sql = """
      SELECT id, request_id, reserved_at, window_start, held_microcents, charged_microcents, labels
      FROM exagent_spend_budget_reservations
      WHERE scope = $1 AND id > $2
      ORDER BY id LIMIT $3
      """

      with {:ok, rows} <-
             read_rows(repo, sql, [scope, opts[:after] || "", opts[:limit] + 1], opts[:timeout]) do
        {rows, extra} = Enum.split(rows, opts[:limit])
        items = Enum.map(rows, &statement_entry/1)
        cursor = if extra != [], do: List.last(items).id
        {:ok, %{items: items, cursor: cursor}}
      end
    end

    defp statement_entry([id, request_id, reserved_at, window_start, held, charged, labels]) do
      %{
        id: id,
        request_id: request_id,
        reserved_at: reserved_at,
        window_start: window_start,
        held_cents: Money.from_microcents(held),
        charged_cents: if(is_integer(charged), do: Money.from_microcents(charged)),
        labels: Budget.bounded_labels(labels)
      }
    end

    @doc validated_options: {@page_options, []}
    @doc """
    Lists pending reservations by ID within this account. Options include
    `:limit` (1–1,000, default 100), `:after` (the last page's final ID) and
    `:timeout` (5,000 ms by default). An empty list means this page has no
    pending reservations. The host authorizes account selection.
    """
    @spec pending(t(), keyword()) :: {:ok, [pending()]} | {:error, Budget.unavailable()}
    def pending(%__MODULE__{repo: repo, scope: scope}, opts \\ []) do
      opts = page_opts!(opts, "#{@label}.pending")
      query_pending(repo, scope, opts)
    end

    defp page_opts!(opts, label) do
      opts = Options.validate!(opts, label, @page_options)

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

      opts
    end

    defp query_pending(repo, scope, opts) do
      sql = """
      SELECT id, request_id, held_microcents, reserved_at
      FROM exagent_spend_budget_reservations
      WHERE scope = $1 AND charged_microcents IS NULL AND id > $2
      ORDER BY id LIMIT $3
      """

      with {:ok, rows} <-
             read_rows(repo, sql, [scope, opts[:after] || "", opts[:limit]], opts[:timeout]) do
        {:ok,
         Enum.map(rows, fn [id, request, held, reserved_at] ->
           %{
             id: id,
             request_id: request,
             held_cents: Money.from_microcents(held),
             reserved_at: reserved_at
           }
         end)}
      end
    end

    defp read_rows(repo, sql, params, timeout) do
      case repo.query(sql, params, query_opts(timeout)) do
        {:ok, %{rows: rows}} -> {:ok, rows}
        _ -> @unavailable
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
            | {:error, Budget.unavailable() | :spend_budget_policy_mismatch}
    def reserve(
          %__MODULE__{} = ledger,
          %{id: id, request_id: request_id, amount: amount} = request,
          timeout
        )
        when is_finite_timeout(timeout) and timeout > 0 do
      if Budget.id?(id) and Budget.id?(request_id) and Money.adapter_amount?(amount) and
           amount > 0 do
        opts = query_opts(timeout)
        labels = Budget.bounded_labels(request[:labels])

        transaction(ledger, opts, @unavailable, fn ->
          reserve_amount(ledger, id, request_id, amount, labels, opts)
        end)
      else
        @unavailable
      end
    end

    def reserve(_, _, _), do: @unavailable

    defp reserve_amount(ledger, id, request_id, amount, labels, opts) do
      sql = """
      WITH account AS MATERIALIZED (
        SELECT limit_microcents, window_ms FROM exagent_spend_budget_accounts WHERE scope = $1
      ), created AS (
        INSERT INTO exagent_spend_budget_accounts (scope, limit_microcents, window_ms)
        SELECT $1, $6, $4 WHERE NOT EXISTS (SELECT 1 FROM account)
        ON CONFLICT (scope) DO NOTHING RETURNING limit_microcents, window_ms
      ), policy AS (
        SELECT limit_microcents, window_ms FROM account
        UNION ALL
        SELECT limit_microcents, window_ms FROM created
      ), instant AS MATERIALIZED (
        SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint AS now_ms
        FROM policy WHERE limit_microcents = $6 AND window_ms = $4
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
          (scope, id, request_id, reserved_at, window_start, held_microcents, labels)
        SELECT $1, $2, $3, now_ms, start_ms, $5, $7 FROM totals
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
      UNION ALL
      SELECT 'policy_mismatch', NULL::bigint
      FROM policy WHERE limit_microcents <> $6 OR window_ms <> $4
      """

      case ledger.repo.query(
             sql,
             [
               ledger.scope,
               id,
               request_id,
               ledger.window,
               amount,
               ledger.limit,
               if(map_size(labels) > 0, do: labels)
             ],
             [cache_statement: "exagent_budget_reserve"] ++ opts
           ) do
        {:ok, %{rows: [["reserved", _]]}} -> {:ok, :ok}
        {:ok, %{rows: [["impossible", _]]}} -> {:ok, {:deny, :infinity}}
        {:ok, %{rows: [["unknown", _]]}} -> {:ok, {:deny, :unknown}}
        {:ok, %{rows: [["renewal", delay]]}} -> {:ok, {:deny, delay}}
        {:ok, %{rows: [["policy_mismatch", nil]]}} -> {:ok, @policy_mismatch}
        _ -> @unavailable
      end
    end

    @impl true
    @spec settle(t(), String.t(), Adapter.settlement(), pos_integer()) ::
            :ok | {:error, Adapter.settlement_error()}
    def settle(%__MODULE__{} = ledger, id, outcome, timeout)
        when is_finite_timeout(timeout) and timeout > 0 do
      if Budget.id?(id) and Budget.settlement?(outcome) do
        if in_transaction?(ledger) do
          @unconfirmed
        else
          with :ok <- settle_outcome(ledger, id, outcome, query_opts(timeout)) do
            check_thresholds(ledger, id, outcome, timeout)
            :ok
          end
        end
      else
        @unavailable
      end
    rescue
      _ -> @unconfirmed
    catch
      :exit, _ -> @unconfirmed
    end

    def settle(_, _, _, _), do: @unavailable

    defp settle_outcome(ledger, id, :unused, opts),
      do: settle_outcome(ledger, id, {:priced, 0}, opts)

    defp settle_outcome(ledger, id, {_, _} = outcome, opts) do
      # A charge within the hold can only reduce counted spend. UPDATE's
      # row lock makes checking the hold and settling it atomic. The same
      # applies to a subtotal that leaves the hold unchanged.
      result =
        with_slot(ledger.repo, nil, opts, @unconfirmed, fn ->
          settle_receipt(ledger, id, outcome, false, opts)
        end)

      case result do
        {:ok, result} ->
          result

        :needs_lock ->
          transaction(ledger, opts, @unconfirmed, fn ->
            settle_receipt(ledger, id, outcome, true, opts)
          end)

        error ->
          error
      end
    end

    defp settle_receipt(ledger, id, {:priced, amount}, locked?, opts) do
      sql = """
      UPDATE exagent_spend_budget_reservations
      SET charged_microcents = coalesce(charged_microcents, $3)
      WHERE scope = $1 AND id = $2
        AND ($4 OR (
          current_setting('transaction_isolation') = 'read committed'
          AND (charged_microcents IS NOT NULL OR $3 <= held_microcents)
        ))
      RETURNING charged_microcents
      """

      opts = [cache_statement: "exagent_budget_settle"] ++ opts

      case ledger.repo.query(sql, [ledger.scope, id, amount, locked?], opts) do
        {:ok, %{rows: [[^amount]]}} -> {:ok, :ok}
        {:ok, %{rows: [[_]]}} -> {:ok, @conflict}
        {:ok, %{rows: []}} when not locked? -> :needs_lock
        {:ok, %{rows: []}} -> {:ok, @missing}
        _ -> @unconfirmed
      end
    end

    defp settle_receipt(ledger, id, {:partial, amount}, locked?, opts) do
      sql = """
      UPDATE exagent_spend_budget_reservations
      SET held_microcents = CASE
        WHEN charged_microcents IS NULL THEN greatest(held_microcents, $3)
        ELSE held_microcents
      END
      WHERE scope = $1 AND id = $2
        AND ($4 OR (
          current_setting('transaction_isolation') = 'read committed'
          AND (charged_microcents IS NOT NULL OR $3 <= held_microcents)
        ))
      """

      case ledger.repo.query(sql, [ledger.scope, id, amount, locked?], opts) do
        {:ok, %{num_rows: 1}} -> {:ok, :ok}
        {:ok, %{num_rows: 0}} when not locked? -> :needs_lock
        {:ok, %{num_rows: 0}} -> {:ok, @missing}
        _ -> @unconfirmed
      end
    end

    defp check_thresholds(%{thresholds: [_ | _]} = ledger, id, {:priced, amount}, timeout)
         when amount > 0 do
      Budget.notify_async(fn ->
        claim_thresholds(ledger, id, timeout)
      end)
    end

    defp check_thresholds(_, _, _, _), do: :ok

    # A fresh snapshot sees the acknowledged charge and any earlier commits.
    # Claiming the threshold is separate from applying or retrying the charge.
    defp claim_thresholds(ledger, id, timeout) do
      sql = """
      WITH totals AS MATERIALIZED (
        SELECT r.window_start, a.limit_microcents, (
          SELECT sum(charged_microcents) FROM exagent_spend_budget_reservations
          WHERE scope = $1 AND window_start = r.window_start AND charged_microcents IS NOT NULL
        ) AS charged
        FROM exagent_spend_budget_reservations r
        JOIN exagent_spend_budget_accounts a USING (scope)
        WHERE r.scope = $1 AND r.id = $2 AND r.charged_microcents > 0
      ), claimed AS (
        INSERT INTO exagent_spend_budget_thresholds (scope, window_start, threshold)
        SELECT $1, window_start, threshold
        FROM totals
        CROSS JOIN unnest($3::smallint[]) AS thresholds(threshold)
        WHERE charged * 100 >= limit_microcents::numeric * threshold
        ORDER BY threshold
        ON CONFLICT DO NOTHING
        RETURNING window_start, threshold
      )
      SELECT window_start, threshold, charged, limit_microcents
      FROM claimed JOIN totals USING (window_start)
      ORDER BY threshold
      """

      opts = query_opts(timeout)

      rows =
        with_slot(ledger.repo, nil, opts, @unavailable, fn ->
          ledger.repo.query(sql, [ledger.scope, id, ledger.thresholds], opts)
        end)

      with {:ok, %{rows: rows}} <- rows do
        account = Base.encode16(ledger.scope, case: :lower)

        for [start, threshold, charged, limit] <- rows do
          Budget.threshold_crossed(account, start, threshold, Decimal.to_integer(charged), limit)
        end
      end
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end

    defp transaction(
           %{repo: repo, scope: <<lock::signed-64, _::binary>>} = ledger,
           opts,
           failure,
           operation
         ) do
      sql = "SELECT current_setting('transaction_isolation'), pg_advisory_xact_lock($1::bigint)"

      # An outer transaction could roll back after we acknowledge the write.
      # Take the lock in a separate statement. The READ COMMITTED snapshot
      # for the balance query must follow the preceding writer's commit.
      unless in_transaction?(ledger) do
        with_slot(repo, lock, opts, failure, fn ->
          case repo.transact(
                 fn ->
                   lock_opts = [cache_statement: "exagent_budget_lock"] ++ opts

                   case repo.query(sql, [lock], lock_opts) do
                     {:ok, %{rows: [["read committed", _]]}} -> operation.()
                     _ -> failure
                   end
                 end,
                 opts
               ) do
            {:ok, receipt} -> receipt
            _ -> failure
          end
        end)
      else
        failure
      end
    rescue
      _ -> failure
    catch
      :exit, _ -> failure
    end

    defp with_slot(repo, lock, opts, failure, operation) do
      # Repo.checkout/2 exposes ownership through checked_out?/0. SQL Sandbox
      # keeps its checkout and advisory locks across calls outside the Repo's
      # tracking, so its ownership pool must also bypass local admission.
      with server when is_pid(server) <- Process.whereis(Admission),
           true <- function_exported?(repo, :get_dynamic_repo, 0),
           true <- function_exported?(repo, :checked_out?, 0),
           false <- repo.checked_out?(),
           meta = Ecto.Adapter.lookup_meta(repo.get_dynamic_repo()),
           false <- Keyword.get(meta.opts, :pool) == DBConnection.Ownership do
        pool = pool_pid(meta)
        capacity = max(div(Keyword.get(meta.opts, :pool_size, 1), 2), 1)
        deadline = opts[:deadline]
        checkout = fn -> Admission.run(server, pool, capacity, deadline, failure, operation) end

        if lock do
          # Let one local writer get to the SQL lock while its predecessor
          # commits, keeping the handoff inside PostgreSQL.
          Admission.run(server, {meta.pid, lock}, 2, deadline, failure, checkout)
        else
          checkout.()
        end
      else
        _ -> operation.()
      end
    end

    defp pool_pid(%{partition_supervisor: {name, _}}),
      do: PartitionSupervisor.whereis_name({name, self()})

    defp pool_pid(%{pid: pid}), do: pid

    defp query_opts(timeout),
      do: [deadline: CallTimeout.deadline(timeout), log: false, telemetry_event: nil]
  end
end
