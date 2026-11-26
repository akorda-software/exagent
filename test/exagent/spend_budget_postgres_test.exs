defmodule ExAgent.SpendBudgetPostgresTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Run, RunError, TestRepo}
  alias ExAgent.UsageLimits.Budget
  alias Budget.Postgres

  @moduletag :postgres
  @window 86_400_000
  @timeout 5_000

  defmodule ReplicaRepo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule LoseReserveAck do
    @behaviour ExAgent.UsageLimits.Budget.Adapter

    @impl true
    def reserve(ledger, request, timeout) do
      with :ok <- Postgres.reserve(ledger, request, timeout), do: Process.sleep(:infinity)
    end

    @impl true
    defdelegate settle(ledger, id, outcome, timeout), to: Postgres
  end

  setup_all do
    Enum.each(Postgres.migration_sql(:up), &TestRepo.query!/1)
    :ok
  end

  test "independent pools cannot overbook a tenant and a second tenant has its own ledger" do
    start_supervised!({ReplicaRepo, TestRepo.config()})
    tenant = Run.new_id("budget_tenant")
    left = account(tenant)
    right = account(tenant, ReplicaRepo)
    unrelated = account(Run.new_id("other_tenant"))
    first = request("one", 60)
    second = request("two", 60)
    owner = self()

    tasks =
      for {ledger, request} <- [{left, first}, {right, second}] do
        Task.async(fn ->
          send(owner, {:ready, self()})

          receive do
            :reserve -> Postgres.reserve(ledger, request, @timeout)
          end
        end)
      end

    assert_receive {:ready, a}
    assert_receive {:ready, b}
    send(a, :reserve)
    send(b, :reserve)
    assert Enum.sort(Task.await_many(tasks, @timeout)) == [:ok, {:deny, :unknown}]
    assert {:ok, [%{id: id, held_microcents: 60}]} = Postgres.pending(right)
    assert id in [first.id, second.id]
    assert :ok = Postgres.reserve(unrelated, request(id, 60), @timeout)
    assert {:ok, [%{id: ^id, held_microcents: 60}]} = Postgres.pending(unrelated)
  end

  test "duplicate acquisition and conflicting settlement never change a receipt" do
    tenant = Run.new_id("budget_tenant")
    ledger = account(tenant)
    id = "tagged"
    assert :ok = Postgres.reserve(ledger, request(id, 80), @timeout)

    assert {:error, :spend_budget_unavailable} =
             Postgres.reserve(ledger, request(id, 1), @timeout)

    changed = Postgres.new(TestRepo, scope: tenant, limit_microcents: 1_000, window_ms: @window)

    assert {:error, :spend_budget_unavailable} =
             Postgres.reserve(changed, request("changed", 1), @timeout)

    assert :ok = Postgres.settle(ledger, id, {:partial, 5}, @timeout)
    assert {:ok, [%{held_microcents: 80}]} = Postgres.pending(ledger)
    assert :ok = Postgres.settle(ledger, id, {:partial, 95}, @timeout)
    assert {:ok, [%{held_microcents: 95}]} = Postgres.pending(ledger)

    config = budget(ledger)
    assert :ok = Budget.reconcile(config, id, 30)
    assert :ok = Budget.reconcile(config, id, 30)
    assert {:error, :budget_settlement_conflict} = Budget.reconcile(config, id, 20)
    assert {:error, :budget_reservation_not_found} = Budget.reconcile(config, "absent", 0)
    assert :ok = Postgres.reserve(ledger, request("new", 70), @timeout)
    assert {:deny, delay} = Postgres.reserve(ledger, request("excess", 1), @timeout)
    assert delay in 1..@window
    assert {:ok, [%{id: "new", held_microcents: 70}]} = Postgres.pending(ledger)
  end

  test "a current charge gives a renewal delay and old unknowns still consume the new window" do
    ledger = account(Run.new_id("budget_tenant"))
    assert :ok = Postgres.reserve(ledger, request("spent", 55), @timeout)
    assert :ok = Postgres.settle(ledger, "spent", {:priced, 55}, @timeout)
    assert :ok = Postgres.reserve(ledger, request("unknown", 40), @timeout)
    assert {:deny, :infinity} = Postgres.reserve(ledger, request("impossible", 101), @timeout)
    assert {:deny, wait} = Postgres.reserve(ledger, request("next", 60), @timeout)
    assert wait in 1..@window

    # Place these two rows in the preceding window without sleeping across it.
    TestRepo.query!(
      """
      UPDATE exagent_spend_budget_reservations
      SET window_start = window_start - $2::bigint WHERE scope = $1
      """,
      [ledger.scope, @window]
    )

    assert {:deny, :unknown} = Postgres.reserve(ledger, request("next", 61), @timeout)
    assert :ok = Postgres.reserve(ledger, request("next", 60), @timeout)
    assert {:ok, [%{id: "next"}]} = Postgres.pending(ledger, limit: 1)

    assert {:ok, [%{id: "unknown", held_microcents: 40}]} =
             Postgres.pending(ledger, after: "next")

    assert :ok = Budget.reconcile(budget(ledger), "unknown", 40)
    assert :ok = Postgres.reserve(ledger, request("after", 40), @timeout)
  end

  test "killing a run after dispatch preserves the balance hold across owners" do
    ledger = account(Run.new_id("budget_tenant"))
    owner = self()

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(owner, :dispatched)
          Process.sleep(:infinity)
        end
      ]
    }

    task =
      Task.Supervisor.async_nolink(ExAgent.TaskSupervisor, fn ->
        ExAgent.run(ExAgent.new(model: model, spend_budget: budget(ledger, 100)), "input")
      end)

    assert_receive :dispatched, @timeout
    assert nil == Task.shutdown(task, :brutal_kill)
    assert {:ok, [%{id: id, held_microcents: 100}]} = Postgres.pending(ledger)
    agent = ExAgent.new(model: "test", spend_budget: budget(ledger))

    assert {:error, %RunError{reason: {:spend_budget_exceeded, :unknown}}} =
             ExAgent.run(agent, "input")

    assert :ok = Budget.reconcile(budget(ledger), id, 0)
    assert {:ok, %{request_count: 1}} = ExAgent.run(agent, "input")
  end

  test "a lost acknowledgement after commit leaves the hold available for reconciliation" do
    ledger = account(Run.new_id("budget_tenant"))

    budget =
      Budget.new(adapter: {LoseReserveAck, ledger}, reservation_microcents: 100, timeout: 500)

    assert {:error, %RunError{reason: :spend_budget_unavailable, partial: %{request_count: 0}}} =
             ExAgent.run(ExAgent.new(model: "test", spend_budget: budget), "input")

    assert {:ok, [%{id: id, held_microcents: 100}]} = Postgres.pending(ledger)
    assert {:deny, :unknown} = Postgres.reserve(ledger, request("blocked", 1), @timeout)
    assert :ok = Budget.reconcile(budget, id, 0)
    assert {:ok, []} = Postgres.pending(ledger)
  end

  defp account(scope, repo \\ TestRepo),
    do: Postgres.new(repo, scope: scope, limit_microcents: 100, window_ms: @window)

  defp budget(ledger, amount \\ 50),
    do: Budget.new(adapter: {Postgres, ledger}, reservation_microcents: amount)

  defp request(id, amount), do: %{id: id, request_id: "model_request", amount: amount}
end
