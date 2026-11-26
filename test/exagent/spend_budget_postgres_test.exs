defmodule ExAgent.SpendBudgetPostgresTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Media, Message, Run, RunError, Store, TestRepo, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Message.Usage
  alias ExAgent.Test.MCPHTTPServer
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

  test "a hold from the previous SQL schema reopens and settles at the same precision" do
    tenant = Run.new_id("legacy_tenant")
    scope = :crypto.hash(:sha256, ["exagent.spend_budget:", tenant])
    held = 9_223_372_036_854_775_807
    cents = Decimal.new("9223372036854.775807")

    TestRepo.query!(
      "INSERT INTO exagent_spend_budget_accounts (scope, limit_microcents, window_ms)
       VALUES ($1, $2, $3)",
      [scope, held, @window]
    )

    TestRepo.query!(
      "INSERT INTO exagent_spend_budget_reservations
       (scope, id, request_id, reserved_at, window_start, held_microcents)
       VALUES ($1, 'legacy', 'request', 1, 0, $2)",
      [scope, held]
    )

    ledger = Postgres.new(TestRepo, scope: tenant, window_ms: @window, limit_cents: cents)
    assert {:ok, [%{id: "legacy", held_cents: ^cents}]} = Postgres.pending(ledger)
    assert :ok = Budget.reconcile(budget(ledger), "legacy", cents)
    assert {:ok, []} = Postgres.pending(ledger)

    assert [[^held]] =
             TestRepo.query!(
               "SELECT charged_microcents FROM exagent_spend_budget_reservations
                WHERE scope = $1 AND id = 'legacy'",
               [scope]
             ).rows
  end

  test "the account ceiling rounds down so it cannot admit more than configured" do
    tenant = Run.new_id("fractional_ceiling")
    ledger = Postgres.new(TestRepo, scope: tenant, limit_cents: 0.0000019, window_ms: @window)
    assert {:deny, :infinity} = Postgres.reserve(ledger, request("too-large", 2), @timeout)
    assert :ok = Postgres.reserve(ledger, request("fits", 1), @timeout)
    assert {:ok, [%{id: "fits", held_cents: 0.000001}]} = Postgres.pending(ledger)
  end

  test "an authorized plan change preserves charges and holds, and fences stale handles" do
    start_supervised!({ReplicaRepo, TestRepo.config()})
    tenant = Run.new_id("policy")
    old = account(tenant)
    replica = account(tenant, ReplicaRepo)

    assert {:error, :budget_account_not_found} =
             Postgres.update_limits(old, limit_cents: 0.00015)

    assert :ok = Postgres.reserve(old, request("billed", 40), @timeout)
    assert :ok = Postgres.settle(old, "billed", {:priced, 40}, @timeout)
    assert :ok = Postgres.reserve(old, request("held", 10), @timeout)

    assert {:ok, upgraded} =
             Postgres.update_limits(old, limit_cents: 0.00015)

    assert {:ok, ^upgraded} =
             Postgres.update_limits(old, limit_cents: 0.00015)

    assert {:error, :spend_budget_policy_mismatch} =
             Postgres.update_limits(replica, limit_cents: 0.0002)

    agent = ExAgent.new(model: "test", spend_budget: budget(replica))

    assert {:error,
            %RunError{reason: :spend_budget_policy_mismatch, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "prompt")

    assert {:ok, [%{id: "held"}]} = Postgres.pending(upgraded)
    assert {:deny, _} = Postgres.reserve(upgraded, request("too-much", 101), @timeout)
    assert :ok = Postgres.reserve(upgraded, request("fits", 100), @timeout)
    assert :ok = Postgres.settle(replica, "held", {:priced, 10}, @timeout)
  end

  test "a confirmed charge within its hold does not wait for the account lock" do
    tenant = Run.new_id("settlement")
    ledger = account(tenant)
    assert :ok = Postgres.reserve(ledger, request("lower", 40), @timeout)
    assert :ok = Postgres.reserve(ledger, request("higher", 40), @timeout)
    owner = self()
    <<lock::signed-64, _::binary>> = ledger.scope

    locker =
      Task.async(fn ->
        TestRepo.transact(fn ->
          TestRepo.query!("SELECT pg_advisory_xact_lock($1::bigint)", [lock], log: false)
          send(owner, :account_locked)

          receive do
            :unlock -> {:ok, :released}
          end
        end)
      end)

    assert_receive :account_locked, @timeout

    try do
      assert :ok = Postgres.settle(ledger, "lower", {:priced, 30}, 1_000)
      assert :ok = Postgres.settle(ledger, "lower", {:priced, 30}, 1_000)

      assert {:error, :budget_settlement_conflict} =
               Postgres.settle(ledger, "lower", {:priced, 99}, 1_000)

      assert {:error, :result_unconfirmed} =
               Postgres.settle(ledger, "higher", {:priced, 60}, 100)

      assert {:ok, [%{id: "higher", held_cents: 0.00004}]} = Postgres.pending(ledger)
    after
      send(locker.pid, :unlock)
      assert {:ok, :released} = Task.await(locker, @timeout)
    end

    assert :ok = Postgres.settle(ledger, "higher", {:priced, 60}, @timeout)
    assert {:ok, []} = Postgres.pending(ledger)
  end

  test "media and a durable priced tool share the same account and unknown cost keeps its hold" do
    ledger =
      Postgres.new(TestRepo, scope: Run.new_id("shared"), limit_cents: 1, window_ms: @window)

    media_budget = Budget.new(adapter: {Postgres, ledger}, reservation_cents: 0.8)
    budget = Budget.new(adapter: {Postgres, ledger}, reservation_cents: 0.1)
    owner = self()

    server =
      start_supervised!(
        {MCPHTTPServer,
         owner: owner, handler: fn _ -> {200, [{"content-type", "audio/wav"}], "audio"} end}
      )

    url = MCPHTTPServer.url(server) |> String.replace_suffix("/mcp", "/v1")

    media_opts = [
      req_llm: [api_key: "offline-only", base_url: url],
      spend_budget: media_budget,
      price_per_unit_cents: 0.1
    ]

    assert {:ok, %{usage: usage}} = Media.speak("openai:tts-1", "one", media_opts)
    assert usage.accounting["cost"]["cents"] == 0.3
    assert {:ok, []} = Postgres.pending(ledger)

    tool =
      Tool.new(
        name: "metered",
        reservation_cents: 0.75,
        call: fn _, _ ->
          send(owner, :tool_called)
          "unpriced"
        end
      )

    agent = ExAgent.new(model: priced_tool_model(), tools: [tool], spend_budget: budget)
    store = Store.scoped({Store.Postgres, TestRepo}, Run.new_id("budget"))

    config = %{
      store: store,
      id: "denied",
      durability: :durable,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "budget", "version" => "1"},
      policy: %{"id" => "budget", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    assert {:error,
            %RunError{reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, wait}}}} =
             ExAgent.run(agent, "prompt", continuation: config)

    assert is_integer(wait) and wait > 0
    refute_received :tool_called
    assert {:ok, %{effects: effects}} = Continuation.get(store, config.id)

    assert [%{status: :not_executed, idempotency_key: nil}] =
             Enum.filter(effects, &(&1.kind == :tool))

    agent = %{agent | tools: [%{tool | reservation_cents: 0.5}]}
    config = %{config | id: "allowed"}
    assert {:ok, %{output: "done"} = result} = ExAgent.run(agent, "prompt", continuation: config)
    assert_received :tool_called

    assert {:ok, [%{id: id, held_cents: 0.5, request_id: "call_v2_" <> _}]} =
             Postgres.pending(ledger)

    assert {:error, %RunError{reason: {:continuation_not_ready, :completed}}} =
             ExAgent.resume(agent, result.continuation, continuation: config)

    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)

    refute_received :tool_called
    assert {:ok, [%{id: ^id, held_cents: 0.5}]} = Postgres.pending(ledger)

    assert {:error,
            %Media.Error{
              reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}
            }} =
             Media.speak("openai:tts-1", "one", media_opts)

    assert length(MCPHTTPServer.journal(server)) == 1
    assert :ok = Budget.reconcile(budget, id, 0.1)
    assert {:ok, []} = Postgres.pending(ledger)
  end

  defp priced_tool_model do
    usage = Usage.with_estimated_cost(nil, 0)
    call = %ToolCall{tool_name: "metered", tool_call_id: "metered", args: %{}}

    %ExAgent.Models.Test{
      script: [
        Message.new_response([call], finish_reason: :tool_calls, usage: usage),
        Message.new_response([%Message.Part.Text{content: "done"}],
          finish_reason: :stop,
          usage: usage
        )
      ]
    }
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
    assert {:ok, [%{id: id, held_cents: 0.00006}]} = Postgres.pending(right)
    assert id in [first.id, second.id]
    assert :ok = Postgres.reserve(unrelated, request(id, 60), @timeout)
    assert {:ok, [%{id: ^id, held_cents: 0.00006}]} = Postgres.pending(unrelated)
  end

  test "duplicate acquisition and conflicting settlement never change a receipt" do
    tenant = Run.new_id("budget_tenant")
    ledger = account(tenant)
    id = "tagged"
    assert :ok = Postgres.reserve(ledger, request(id, 80), @timeout)

    assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
             Postgres.reserve(ledger, request(id, 1), @timeout)

    changed = Postgres.new(TestRepo, scope: tenant, limit_cents: 0.001, window_ms: @window)

    assert {:error, :spend_budget_policy_mismatch} =
             Postgres.reserve(changed, request("changed", 1), @timeout)

    assert :ok = Postgres.settle(ledger, id, {:partial, 5}, @timeout)
    assert {:ok, [%{held_cents: 0.00008}]} = Postgres.pending(ledger)
    assert :ok = Postgres.settle(ledger, id, {:partial, 95}, @timeout)
    assert {:ok, [%{held_cents: 0.000095}]} = Postgres.pending(ledger)

    config = budget(ledger)
    assert :ok = Budget.reconcile(config, id, 0.00003)
    assert :ok = Budget.reconcile(config, id, 0.00003)
    assert {:error, :budget_settlement_conflict} = Budget.reconcile(config, id, 0.00002)
    assert {:error, :budget_reservation_not_found} = Budget.reconcile(config, "absent", 0)
    assert :ok = Postgres.reserve(ledger, request("new", 70), @timeout)
    assert {:deny, delay} = Postgres.reserve(ledger, request("excess", 1), @timeout)
    assert delay in 1..@window
    assert {:ok, [%{id: "new", held_cents: 0.00007}]} = Postgres.pending(ledger)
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

    assert {:ok, [%{id: "unknown", held_cents: 0.00004}]} =
             Postgres.pending(ledger, after: "next")

    assert :ok = Budget.reconcile(budget(ledger), "unknown", 0.00004)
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
    assert {:ok, [%{id: id, held_cents: 0.0001}]} = Postgres.pending(ledger)
    agent = ExAgent.new(model: "test", spend_budget: budget(ledger))

    assert {:error,
            %RunError{reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}}} =
             ExAgent.run(agent, "input")

    assert :ok = Budget.reconcile(budget(ledger), id, 0)
    assert {:ok, %{request_count: 1}} = ExAgent.run(agent, "input")
  end

  test "a lost acknowledgement after commit leaves the hold available for reconciliation" do
    ledger = account(Run.new_id("budget_tenant"))

    budget =
      Budget.new(adapter: {LoseReserveAck, ledger}, reservation_cents: 0.0001, timeout: 500)

    assert {:error,
            %RunError{
              reason: {:accounting_unavailable, "cost", :budget_unavailable},
              partial: %{request_count: 0}
            }} =
             ExAgent.run(ExAgent.new(model: "test", spend_budget: budget), "input")

    assert {:ok, [%{id: id, held_cents: 0.0001}]} = Postgres.pending(ledger)
    assert {:deny, :unknown} = Postgres.reserve(ledger, request("blocked", 1), @timeout)
    assert :ok = Budget.reconcile(budget, id, 0)
    assert {:ok, []} = Postgres.pending(ledger)
  end

  defp account(scope, repo \\ TestRepo),
    do: Postgres.new(repo, scope: scope, limit_cents: 0.0001, window_ms: @window)

  defp budget(ledger, amount \\ 50),
    do: Budget.new(adapter: {Postgres, ledger}, reservation_cents: amount / 1_000_000)

  defp request(id, amount), do: %{id: id, request_id: "model_request", amount: amount}
end
