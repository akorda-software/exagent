defmodule ExAgent.UsageLimits.Budget.ETS do
  @moduledoc stability: :stable
  @moduledoc """
  A supervised local spend account with a read-only ETS balance.

  **Stability — Stable.**

      {ExAgent.UsageLimits.Budget.ETS,
       name: MyApp.BudgetLedger, limit_cents: 500, window_ms: :timer.hours(24)}

  Use `{ExAgent.UsageLimits.Budget.ETS, MyApp.BudgetLedger}` as the budget's
  adapter. Windows align to the Unix epoch. Closed charges count in their
  reservation window. Outstanding holds count across windows, including ones
  with an unknown charge. The owner serializes mutations. Balance reads use
  one committed snapshot directly from ETS.

  A local account is volatile. Its owner and table must stay alive to keep
  holds, receipts and threshold claims. Each owner keeps up to
  `:max_receipts` receipts (10,000 by default) and refuses further admissions
  when full. Keeping the receipts preserves duplicate protection and
  idempotent settlement. Use PostgreSQL for durable accounts across replicas.

  Opt into candidate threshold events with `:thresholds`, a list of distinct whole
  percentages from 1 to 100. A positive confirmed charge can trigger each
  reached threshold once per original window in this account.
  """

  use GenServer
  @behaviour ExAgent.UsageLimits.Budget.Adapter

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
  alias ExAgent.{CallTimeout, Options}
  alias ExAgent.UsageLimits.{Budget, Money}

  @label "UsageLimits.Budget.ETS"
  @max_receipts 10_000
  @required [:name, :limit_cents, :window_ms]
  @options @required ++ [thresholds: [], max_receipts: @max_receipts]
  @unavailable {:error, {:accounting_unavailable, "cost", :budget_unavailable}}
  @unconfirmed {:error, :result_unconfirmed}

  @doc validated_options: {@options, @required}, candidate_options: [:thresholds]
  @doc "Builds a child specification with an ID scoped to the account name."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    state = configure!(opts)
    %{id: {__MODULE__, state.name}, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc validated_options: {@options, @required}, candidate_options: [:thresholds]
  @doc "Starts a linked local account. The owner and the table use the given name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    state = configure!(opts)
    GenServer.start_link(__MODULE__, state, name: state.name)
  end

  defp configure!(opts) do
    opts = Options.validate!(opts, @label, @options, @required)

    name = Options.ets_name!([name: opts[:name]], __MODULE__)
    max_receipts = opts[:max_receipts]

    Options.check!(
      is_integer(max_receipts) and max_receipts > 0,
      @label,
      :max_receipts,
      "a positive integer"
    )

    %{
      name: name,
      limit: Budget.limit!(opts[:limit_cents], @label),
      window: Budget.window!(opts[:window_ms], @label),
      thresholds: Budget.thresholds!(opts[:thresholds], @label),
      max_receipts: max_receipts,
      held: 0,
      buckets: %{}
    }
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl GenServer
  def init(state) do
    :ets.new(state.name, [:set, :protected, :named_table, read_concurrency: true])
    publish_balance(state)
    {:ok, state}
  end

  @impl true
  def balance(name, timeout)
      when is_atom(name) and is_finite_timeout(timeout) and timeout > 0 do
    now = System.system_time(:millisecond)

    case :ets.lookup(name, :balance) do
      [{:balance, limit, window, held, buckets}] ->
        start = window_start(now, window)
        {charged, _} = Map.get(buckets, start, {0, []})
        {:ok, Budget.balance_snapshot(start, limit, charged, held)}

      [] ->
        @unavailable
    end
  rescue
    ArgumentError -> @unavailable
  end

  def balance(_, _), do: @unavailable

  @impl true
  def reserve(name, %{id: id, request_id: request_id, amount: amount}, timeout)
      when is_atom(name) and is_finite_timeout(timeout) and timeout > 0 do
    if Budget.id?(id) and Budget.id?(request_id) and Money.adapter_amount?(amount) and amount > 0 do
      write(name, {:reserve, id, amount}, timeout, @unavailable)
    else
      @unavailable
    end
  end

  def reserve(_, _, _), do: @unavailable

  @impl true
  def settle(name, id, outcome, timeout)
      when is_atom(name) and is_finite_timeout(timeout) and timeout > 0 do
    if Budget.id?(id) and Budget.settlement?(outcome) do
      case write(name, {:settle, id, outcome}, timeout, @unconfirmed) do
        {:ok, start, charged, limit, [_ | _] = thresholds} ->
          Budget.notify_async(fn ->
            for threshold <- thresholds do
              Budget.threshold_crossed(name, start, threshold, charged, limit)
            end
          end)

        reply ->
          reply
      end
    else
      @unavailable
    end
  end

  def settle(_, _, _, _), do: @unavailable

  defp write(name, command, timeout, failure) do
    GenServer.call(name, {command, CallTimeout.deadline(timeout), failure}, timeout)
  catch
    :exit, _ -> failure
  end

  @impl GenServer
  def handle_call({command, deadline, failure}, _from, state) do
    {reply, state} =
      if CallTimeout.remaining(deadline) == 0,
        do: {failure, state},
        else: apply_command(command, state)

    {:reply, reply, state}
  end

  defp apply_command({:reserve, id, amount}, state) do
    now = System.system_time(:millisecond)
    start = window_start(now, state.window)
    {charged, _} = Map.get(state.buckets, start, {0, []})
    held = state.held + amount

    cond do
      :ets.member(state.name, {:receipt, id}) ->
        {@unavailable, state}

      amount > state.limit ->
        {{:deny, :infinity}, state}

      held > state.limit ->
        {{:deny, :unknown}, state}

      held + charged > state.limit ->
        {{:deny, state.window - (now - start)}, state}

      :ets.info(state.name, :size) > state.max_receipts ->
        {@unavailable, state}

      true ->
        :ets.insert(state.name, {{:receipt, id}, start, amount, nil})
        {:ok, publish_balance(%{state | held: held})}
    end
  end

  defp apply_command({:settle, id, outcome}, state) do
    case :ets.lookup(state.name, {:receipt, id}) do
      [receipt] -> settle_receipt(state, receipt, outcome)
      [] -> {{:error, :budget_reservation_not_found}, state}
    end
  end

  defp settle_receipt(state, receipt, :unused), do: settle_receipt(state, receipt, {:priced, 0})

  defp settle_receipt(state, {key, start, hold, nil}, {:partial, amount}) do
    updated = max(hold, amount)
    :ets.insert(state.name, {key, start, updated, nil})
    {:ok, publish_balance(%{state | held: state.held + updated - hold})}
  end

  defp settle_receipt(state, {key, start, hold, nil}, {:priced, amount}) do
    {charged, claimed} = Map.get(state.buckets, start, {0, []})
    total = charged + amount

    reached =
      for threshold <- state.thresholds,
          amount > 0 and total * 100 >= state.limit * threshold and threshold not in claimed,
          do: threshold

    :ets.insert(state.name, {key, start, hold, amount})

    state = %{
      state
      | held: state.held - hold,
        buckets: Map.put(state.buckets, start, {total, claimed ++ reached})
    }

    reply = if reached == [], do: :ok, else: {:ok, start, total, state.limit, reached}
    {reply, publish_balance(state)}
  end

  defp settle_receipt(state, {_, _, _, amount}, {:priced, amount}), do: {:ok, state}
  defp settle_receipt(state, _receipt, {:partial, _}), do: {:ok, state}

  defp settle_receipt(state, _receipt, {:priced, _}),
    do: {{:error, :budget_settlement_conflict}, state}

  defp publish_balance(state) do
    :ets.insert(state.name, {:balance, state.limit, state.window, state.held, state.buckets})
    state
  end

  defp window_start(now, window), do: div(now, window) * window
end
