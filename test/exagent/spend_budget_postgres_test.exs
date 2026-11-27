defmodule ExAgent.SpendBudgetPostgresTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias ExAgent.{Continuation, Media, Message, Run, RunError, Store, TestRepo, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Message.Usage
  alias ExAgent.Test.MCPHTTPServer
  alias ExAgent.UsageLimits.Budget
  alias Budget.Postgres
  alias Postgres.Admission

  @moduletag :postgres
  @window 86_400_000
  @timeout 5_000

  defmodule ReplicaRepo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule ExAgentSchema do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up()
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
    assert Ecto.Migrator.up(TestRepo, 2, ExAgentSchema, log: false) in [:ok, :already_up]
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

    assert {:ok, %{items: [%{id: "legacy", charged_cents: ^cents, labels: %{}}], cursor: nil}} =
             Postgres.statement(ledger, [])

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

    assert {:ok,
            %{limit_cents: 0.00015, charged_cents: 0.00004, held_cents: 0.00001, partial?: true}} =
             Budget.balance(budget(replica), [])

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

      assert :ok = Postgres.settle(ledger, "higher", {:partial, 30}, 1_000)

      assert {:error, :result_unconfirmed} =
               Postgres.settle(ledger, "higher", {:partial, 60}, 100)

      assert {:error, :result_unconfirmed} =
               Postgres.settle(ledger, "higher", {:priced, 60}, 100)

      assert {:ok, [%{id: "higher", held_cents: 0.00004}]} = Postgres.pending(ledger)

      assert {:ok,
              %{limit_cents: 0.0001, charged_cents: 0.00003, held_cents: 0.00004, partial?: true}} =
               Budget.balance(budget(ledger), timeout: 1_000)
    after
      send(locker.pid, :unlock)
      assert {:ok, :released} = Task.await(locker, @timeout)
    end

    assert :ok = Postgres.settle(ledger, "higher", {:priced, 60}, @timeout)
    assert {:ok, []} = Postgres.pending(ledger)
  end

  test "hot account writers wait outside the pool and abandoned waiters leave no hold" do
    start_supervised!({ReplicaRepo, Keyword.put(TestRepo.config(), :pool_size, 6)})
    ledger = account(Run.new_id("hot"), ReplicaRepo)
    independent = account(Run.new_id("independent"), ReplicaRepo)
    assert :ok = Postgres.reserve(ledger, request("held", 10), @timeout)
    <<lock::signed-64, _::binary>> = ledger.scope
    key = {Ecto.Adapter.lookup_meta(ReplicaRepo).pid, lock}
    owner = self()

    locker =
      Task.async(fn ->
        ReplicaRepo.transact(fn ->
          ReplicaRepo.query!("SELECT pg_advisory_xact_lock($1::bigint)", [lock], log: false)
          send(owner, :account_locked)

          receive do
            :reserve_inside_transaction ->
              reservation = Postgres.reserve(ledger, request("nested", 10), @timeout)
              send(owner, {:nested_reservation, reservation})
              agent = ExAgent.new(model: "test", spend_budget: budget(ledger))
              send(owner, {:nested_run, ExAgent.run(agent, "same transaction")})
              send(owner, {:nested_settlement, Budget.reconcile(budget(ledger), "held", 0.00002)})
              receive do: (:unlock -> :ok)

            :unlock ->
              :ok
          end

          {:ok, :released}
        end)
      end)

    assert_receive :account_locked, @timeout

    writers =
      for index <- 1..8 do
        Task.async(fn -> Postgres.reserve(ledger, request("id-#{index}", 10), @timeout) end)
      end

    try do
      wait_for_hot_queue(key, System.monotonic_time(:millisecond) + 2_000)
      send(locker.pid, :reserve_inside_transaction)

      assert_receive {:nested_reservation,
                      {:error, {:accounting_unavailable, "cost", :budget_unavailable}}},
                     1_000

      assert_receive {:nested_run,
                      {:error,
                       %RunError{
                         reason: {:accounting_unavailable, "cost", :budget_unavailable},
                         partial: %{request_count: 0}
                       }}},
                     1_000

      assert_receive {:nested_settlement, {:error, :result_unconfirmed}}, 1_000

      store = Store.scoped({Store.Postgres, ReplicaRepo}, Run.new_id("c7_under_budget_load"))
      config = continuation(store, "unrelated")
      agent = ExAgent.new(model: "test")
      assert {:ok, %{status: :succeeded}} = ExAgent.run(agent, "checkpoint", continuation: config)
      assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
      assert :ok = Postgres.reserve(independent, request("independent", 10), @timeout)

      assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
               Postgres.reserve(ledger, request("expired", 10), 50)

      # At least six callers are waiting without a database connection.
      # Killing any writer must also release its admission ticket.
      assert nil == Task.shutdown(List.last(writers), :brutal_kill)
    after
      send(locker.pid, :unlock)
    end

    assert {:ok, :released} = Task.await(locker, @timeout)
    assert Task.await_many(Enum.drop(writers, -1), @timeout) == List.duplicate(:ok, 7)
    assert {:ok, %{items: receipts, cursor: nil}} = Postgres.statement(ledger, [])
    assert Enum.map(receipts, & &1.id) == ["held" | for(index <- 1..7, do: "id-#{index}")]
    assert [%{id: "held", held_cents: 0.00001, charged_cents: nil} | _] = receipts
    assert :ok = Postgres.reserve(ledger, request("follow-up", 10), @timeout)
  end

  test "a sandbox owner can write again while other checkouts wait for its account lock" do
    start_supervised!({ReplicaRepo, Keyword.put(TestRepo.config(), :pool, Sandbox)})
    assert :ok = Sandbox.mode(ReplicaRepo, :manual)
    assert :ok = Sandbox.checkout(ReplicaRepo)
    ledger = account(Run.new_id("sandbox"), ReplicaRepo)
    assert :ok = Postgres.reserve(ledger, request("first", 10), @timeout)
    parent = self()

    writers =
      for index <- 1..2 do
        Task.async(fn ->
          assert :ok = Sandbox.checkout(ReplicaRepo)
          %{rows: [[pid]]} = ReplicaRepo.query!("SELECT pg_backend_pid()", [], log: false)
          send(parent, {:backend, self(), pid})

          try do
            Postgres.reserve(ledger, request("waiter-#{index}", 10), @timeout)
          after
            Sandbox.checkin(ReplicaRepo)
          end
        end)
      end

    try do
      pids =
        for %{pid: writer} <- writers do
          assert_receive {:backend, ^writer, pid}, 2_000
          pid
        end

      wait_for_advisory_locks(pids, System.monotonic_time(:millisecond) + 2_000)
      assert :ok = Postgres.reserve(ledger, request("second", 10), 1_000)
    after
      Sandbox.checkin(ReplicaRepo)
    end

    assert Task.await_many(writers, @timeout) == [:ok, :ok]
  end

  defp wait_for_advisory_locks(pids, deadline) do
    %{rows: [[waiting]]} =
      TestRepo.query!(
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND pid = ANY($1)",
        [pids],
        log: false
      )

    if waiting != length(pids) do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(5)
      wait_for_advisory_locks(pids, deadline)
    end
  end

  defp wait_for_hot_queue(key, deadline) do
    %{slots: slots} = :sys.get_state(Admission)

    with {2, queued} <- slots[key], 6 <- :queue.len(queued) do
      :ok
    else
      _ ->
        assert System.monotonic_time(:millisecond) < deadline
        Process.sleep(5)
        wait_for_hot_queue(key, deadline)
    end
  end

  test "statement pages are scoped and retain only bounded labels from admission" do
    ledger = account(Run.new_id("statement"))
    other = account(Run.new_id("statement"))
    model = String.duplicate("é", 32)

    labels = %{
      "kind" => "model",
      "tier" => "flex",
      "model" => model,
      "agent" => model <> "x",
      "freeform" => "prompt content"
    }

    assert :ok = Postgres.reserve(other, request("between", 7), @timeout)
    assert :ok = Postgres.reserve(ledger, Map.put(request("a", 10), :labels, labels), @timeout)
    assert :ok = Postgres.reserve(ledger, request("c", 10), @timeout)
    assert :ok = Postgres.settle(ledger, "c", :unused, @timeout)

    assert {:ok, %{items: [first], cursor: "a" = cursor}} = Postgres.statement(ledger, limit: 1)
    assert first.id == "a"
    assert first.labels == %{"kind" => "model", "tier" => "flex", "model" => model}
    assert first.held_cents == 0.00001
    assert first.charged_cents == nil
    assert first.window_start <= first.reserved_at

    assert {:ok, %{items: [%{id: "c", labels: %{}, charged_cents: 0}], cursor: nil}} =
             Postgres.statement(ledger, limit: 1, after: cursor)

    assert {:ok, %{items: [], cursor: nil}} = Postgres.statement(ledger, after: "c")
  end

  test "replicas claim each percent once for the original window" do
    start_supervised!({ReplicaRepo, TestRepo.config()})
    scope = Run.new_id("threshold")
    opts = [scope: scope, limit_cents: 100, window_ms: @window, thresholds: [75, 50]]
    left = Postgres.new(TestRepo, opts)
    right = Postgres.new(ReplicaRepo, opts)
    account = Base.encode16(left.scope, case: :lower)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:exagent, :usage_limits, :budget, :threshold],
        &__MODULE__.threshold/4,
        {self(), account}
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    assert {:ok, %{window_start: current}} = Budget.balance(budget(left), [])

    for window <- [current - @window, current] do
      first = "left-#{window}"
      second = "right-#{window}"
      assert :ok = Postgres.reserve(left, request(first, 30_000_000), @timeout)
      assert :ok = Postgres.reserve(right, request(second, 50_000_000), @timeout)

      if window != current do
        TestRepo.query!(
          "UPDATE exagent_spend_budget_reservations SET window_start = $2 WHERE scope = $1",
          [left.scope, window]
        )
      end

      replies =
        [{left, first, 30_000_000}, {right, second, 50_000_000}]
        |> Enum.map(fn {ledger, id, amount} ->
          Task.async(fn -> Postgres.settle(ledger, id, {:priced, amount}, @timeout) end)
        end)
        |> Task.await_many(@timeout)

      assert replies == [:ok, :ok]

      assert_receive {:threshold, ^window, 50,
                      %{count: 1, limit_cents: 100, charged_cents: charged}},
                     @timeout

      assert charged in [50, 80]

      assert_receive {:threshold, ^window, 75, %{count: 1, limit_cents: 100, charged_cents: 80}},
                     @timeout

      assert :ok = Postgres.settle(right, first, {:priced, 30_000_000}, @timeout)
      assert :ok = Postgres.settle(left, second, {:priced, 50_000_000}, @timeout)
    end

    refute_receive {:threshold, _, _, _}

    assert %{rows: [[4]]} =
             TestRepo.query!(
               "SELECT count(*) FROM exagent_spend_budget_thresholds WHERE scope = $1",
               [left.scope]
             )
  end

  def threshold(_event, measurements, %{account: account} = meta, {owner, account}) do
    send(owner, {:threshold, meta.window_start, meta.threshold, measurements})
  end

  def threshold(_event, _measurements, _metadata, _context), do: :ok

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
    config = continuation(store, "denied")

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

    assert {:ok, %{charged_cents: nil, held_cents: 0.00004, partial?: true}} =
             Budget.balance(budget(ledger), [])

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

  defp continuation(store, id) do
    %{
      store: store,
      id: id,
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
  end

  defp budget(ledger, amount \\ 50),
    do: Budget.new(adapter: {Postgres, ledger}, reservation_cents: amount / 1_000_000)

  defp request(id, amount), do: %{id: id, request_id: "model_request", amount: amount}
end
