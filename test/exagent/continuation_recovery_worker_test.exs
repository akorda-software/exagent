defmodule ExAgent.ContinuationRecoveryWorkerTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Continuation, Coordination, Retention, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{Lease, Recovery, Recovery.Policy}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @table ExAgent.RecoveryWorkerTest.Store

  defmodule ClockRepo do
    def query(sql, params, opts \\ []) do
      if observer = Process.whereis(__MODULE__.Observer), do: send(observer, {:scan_sql, sql})
      milliseconds = Agent.get(__MODULE__, & &1)
      sql = String.replace(sql, "clock_timestamp()", "to_timestamp(#{milliseconds}/1000.0)")
      TestRepo.query(sql, params, opts)
    end

    defdelegate transaction(fun, opts), to: TestRepo
    defdelegate rollback(reason), to: TestRepo
    defdelegate in_transaction?(), to: TestRepo
  end

  setup context do
    clock = start_supervised!({Agent, fn -> 1_000 end}, id: :clock)

    {adapter, table} =
      case context[:backend] do
        nil ->
          start_supervised!({Store.ETS, name: @table})

          :sys.replace_state(@table, fn {table, headers, _} ->
            {table, headers, fn -> Agent.get(clock, & &1) end}
          end)

          {{Store.ETS, @table}, nil}

        layout ->
          # PostgreSQL's documented Store clock expression is replaced only in
          # this Repo adapter. Transactions, data and lease rows stay real.
          true = Process.register(clock, ClockRepo)

          table = "recovery_#{System.unique_integer([:positive])}"
          assert :ok = Store.Postgres.migrate(TestRepo, table)

          if context[:timers] do
            for sql <- Store.Postgres.migration_sql(:up, version: 7, table: table),
                do: TestRepo.query!(sql)
          end

          if layout == :segmented do
            for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
                do: TestRepo.query!(sql)
          end

          on_exit(fn ->
            for version <- [7, 6],
                sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
                do: TestRepo.query!(sql)

            TestRepo.query!("DROP TABLE #{table}")
          end)

          {{Store.Postgres, {ClockRepo, table: table, segments: layout == :segmented}}, table}
      end

    %{store: Store.scoped(adapter, "tenant-a"), clock: clock, adapter: adapter, table: table}
  end

  @tag :postgres
  @tag backend: :inline
  test "an orphan lease reports its key and recovery proceeds past it",
       %{store: store, clock: clock, adapter: adapter, table: table} do
    claim(store, "real")
    claim(store, "ghost", 1_500)
    {:ok, encoded} = ExAgent.RuntimeIdentity.key(store.namespace, :agent, "ghost")
    root = "agent:" <> encoded
    lease = Store.Postgres.Leases.key(root)
    TestRepo.query!("DELETE FROM #{table} WHERE key = $1", [root])
    time(clock, 2_500)

    issue = %{key: lease, reason: :orphan_lease}

    assert {:ok, %{items: [], issues: [^issue], cursor: cursor}} =
             Store.scan_recovery(store, 1, nil)

    assert is_binary(cursor)
    assert {:ok, %{items: [%{id: "real"}], cursor: nil}} = Store.scan_recovery(store, 1, cursor)

    assert {:ok, %{applied: 1, rejected: 1, issues: [^issue]}} =
             Recovery.sweep(worker(store, []))

    assert {:ok, %{status: :ready}} = Continuation.get(store, "real")
    assert {:error, :not_found} = Continuation.get(store, "ghost")

    report = ExAgent.Mix.Doctor.report(:exagent, store: adapter, check_recovery: true)

    assert %{status: :missing, details: %{key: ^lease, reason: :orphan_lease}} =
             Enum.find(report.checks, &(&1.id == "store.recovery"))

    # A lease against a terminal root is reported even before its horizon.
    TestRepo.query!("DELETE FROM #{table} WHERE key = $1", [lease])
    claim(store, "closed", 5_000)
    assert {:ok, _} = Store.transition(store, :agent, "closed", 2, Fixture.command("cancel"))
    {:ok, terminal} = ExAgent.RuntimeIdentity.key(store.namespace, :agent, "closed")
    terminal_lease = Store.Postgres.Leases.key("agent:" <> terminal)

    TestRepo.query!("INSERT INTO #{table} (key, data) VALUES ($1, $2)", [
      terminal_lease,
      Jason.encode!(%{"lease_until" => 5_000})
    ])

    report = ExAgent.Mix.Doctor.report(:exagent, store: adapter, check_recovery: true)

    assert %{status: :missing, details: %{key: ^terminal_lease, reason: :unexpected_lease}} =
             Enum.find(report.checks, &(&1.id == "store.recovery"))

    time(clock, 5_001)

    assert {:ok, %{items: [], issues: [%{key: ^terminal_lease, reason: :unexpected_lease}]}} =
             Store.scan_recovery(store, 50, nil)
  end

  for backend <- [nil, :inline, :segmented] do
    @tag backend: backend
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} recovery pages contain only expired claims in their own scope",
         %{clock: clock, adapter: adapter, table: table} do
      store = Store.scoped(adapter, "tenant \"á\"\n\0")
      other = Store.scoped(adapter, "tenant \"á\"\t")
      warm = claim(store, "warm")
      claim(other, "outside")

      time(clock, 1_100)
      claim(store, "first", 2_100)
      time(clock, 1_200)
      claim(store, "second", 2_200)
      time(clock, 1_500)

      assert {:ok, %{lease_until: 2_500}} =
               Store.transition(store, :agent, "warm", 2, Lease.command(warm, 1_000))

      if table, do: Process.register(self(), ClockRepo.Observer)
      worker = worker(store, [])

      time(clock, 2_000)
      assert {:ok, %{applied: 0}} = Recovery.sweep(worker)

      if table do
        assert_received {:scan_sql, sql}
        assert sql =~ "WITH sample AS MATERIALIZED"
        assert sql =~ "ORDER BY horizon"
        refute_received {:scan_sql, _}
      end

      time(clock, 2_200)

      assert {:ok, %{items: [%{id: "first"}], cursor: cursor, now: 2_200}} =
               Store.scan_recovery(store, 1, nil)

      assert is_binary(cursor)
      assert {:error, :invalid_scan} = Store.scan_recovery(other, 1, cursor)

      assert {:ok, %{items: [%{id: "second"}], cursor: nil}} =
               Store.scan_recovery(store, 1, cursor)
    end
  end

  for backend <- [:inline, :segmented] do
    @tag :postgres
    @tag backend: backend

    test "#{backend} v6 diagnoses an incomplete index and backfills a legacy claim",
         %{store: store, clock: clock, adapter: adapter, table: table} do
      alias ExAgent.Mix.Doctor

      old = claim(store, "legacy-claim")
      assert {:ok, key} = ExAgent.RuntimeIdentity.key(store.namespace, :agent, "legacy-claim")
      key = "agent:" <> key

      assert %{num_rows: 1} =
               TestRepo.query!("DELETE FROM #{table} WHERE key = $1", [
                 Store.Postgres.Leases.key(key)
               ])

      check = fn ->
        Doctor.report(:exagent, store: adapter, check_recovery: true).checks
        |> Enum.find(&(&1.id == "store.recovery"))
      end

      assert %{status: :missing, details: %{version: 6}} = check.()
      assert {:ok, ^old} = Store.load_record(store, :agent, "legacy-claim")

      create_index = List.last(Store.Postgres.migration_sql(:up, version: 6, table: table))

      assert {:error, %Postgrex.Error{postgres: %{code: :raise_exception}}} =
               TestRepo.query(create_index)

      root = fn ->
        TestRepo.query!(
          "SELECT data, continuation_header, updated_at FROM #{table} WHERE key = $1",
          [
            key
          ]
        ).rows
      end

      contents = root.()

      time(clock, 1_500)
      warm = claim(store, "warm-claim", 2_500)
      time(clock, 1_800)

      assert {:ok, %{lease_until: 2_800}} =
               Store.transition(store, :agent, "warm-claim", 2, Lease.command(warm, 1_000))

      for direction <- [:down, :up] do
        if direction == :up,
          do: assert(:ok = Store.Postgres.rebuild_run_headers(elem(adapter, 1)))

        for sql <- Store.Postgres.migration_sql(direction, version: 6, table: table),
            do: TestRepo.query!(sql)

        if direction == :down do
          assert {:error, {:store_migration_required, 6}} =
                   Store.scan_recovery(store, 50, nil)
        end
      end

      assert %{status: :ok} = check.()
      assert root.() == contents
      assert {:ok, ^old} = Store.load_record(store, :agent, "legacy-claim")
      assert {:ok, %{lease_until: 2_800}} = Continuation.get(store, "warm-claim")

      time(clock, 2_000)
      assert {:ok, %{applied: 1}} = Recovery.sweep(worker(store, []))
      assert {:ok, %{status: :ready, revision: 3}} = Continuation.get(store, "legacy-claim")
    end
  end

  for backend <- [nil, :inline, :segmented] do
    @tag backend: backend
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} sweeps scoped claims by the Store clock and honors renewal",
         %{store: store, clock: clock, adapter: adapter} do
      other = Store.scoped(adapter, "tenant-b")
      renewed = claim(store, "allow")
      claim(store, "deny")
      claim(other, "outside")

      test = self()

      worker =
        worker(store,
          authorize: fn :system, :recover, target ->
            send(test, {:authorize, target.id})
            if target.id == "allow", do: {:ok, "system"}, else: :deny
          end
        )

      assert {:ok, %{applied: 0}} = Recovery.sweep(worker)
      refute_received {:authorize, _}

      time(clock, 1_500)

      assert {:ok, %{lease_until: 2_500}} =
               Store.transition(store, :agent, "allow", 2, Lease.command(renewed, 1_000))

      time(clock, 2_000)
      assert {:ok, %{applied: 0, rejected: 1}} = Recovery.sweep(worker)
      assert_received {:authorize, "deny"}
      refute_received {:authorize, _}

      time(clock, 2_500)
      assert {:ok, %{applied: 1, rejected: 1}} = Recovery.sweep(worker)
      assert_received {:authorize, "allow"}
      refute_received {:authorize, "outside"}

      assert {:ok, %{status: :ready, revision: 3}} = Continuation.get(store, "allow")
      assert {:ok, %{status: :claimed, revision: 2}} = Continuation.get(store, "deny")
      assert {:ok, %{status: :claimed, revision: 2}} = Continuation.get(other, "outside")
    end
  end

  test "leases on separate pages are each visited and a later cycle finds new claims",
       %{store: store, clock: clock} do
    claim(store, "first")
    claim(store, "second")
    worker = worker(store, page_size: 1)
    time(clock, 2_000)

    assert {:ok, %{applied: 1}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 1}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 0}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 0}} = Recovery.sweep(worker)

    time(clock, 1_500)
    claim(store, "third")
    time(clock, 2_000)
    assert {:ok, %{applied: left}} = Recovery.sweep(worker)
    assert {:ok, %{applied: middle}} = Recovery.sweep(worker)
    assert {:ok, %{applied: right}} = Recovery.sweep(worker)
    assert left + middle + right == 1
  end

  test "one worker rotates trusted namespaces without losing a cursor", %{
    adapter: adapter,
    clock: clock
  } do
    a = Store.scoped(adapter, "first")
    b = Store.scoped(adapter, "second")
    outside = Store.scoped(adapter, "outside")
    claim(a, "a-1")
    claim(a, "a-2")
    claim(b, "b-1")
    claim(outside, "outside")
    listed = start_supervised!({Agent, fn -> ["first", "second"] end}, id: :namespaces)

    sweeper =
      worker(adapter, page_size: 1, namespaces: fn -> Agent.get(listed, & &1) end)

    time(clock, 2_000)
    assert {:ok, %{applied: 1}} = Recovery.sweep(sweeper)
    assert {:ok, %{status: :ready}} = Continuation.get(a, "a-1")
    assert {:ok, %{status: :claimed}} = Continuation.get(a, "a-2")
    assert {:ok, %{applied: 1}} = Recovery.sweep(sweeper)
    assert {:ok, %{status: :ready}} = Continuation.get(b, "b-1")

    Agent.update(listed, fn _ -> ["first"] end)
    assert {:ok, %{applied: 1}} = Recovery.sweep(sweeper)
    assert {:ok, %{status: :ready}} = Continuation.get(a, "a-2")
    assert {:ok, %{status: :claimed}} = Continuation.get(outside, "outside")
  end

  for backend <- [nil, :inline, :segmented] do
    @tag backend: backend
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} a restarted sweeper can wake only the exact, authorized recovered revision",
         %{store: store, clock: clock} do
      claim(store, "lost")
      claim(store, "denied")

      assert {:ok, _} =
               Store.transition(
                 store,
                 :agent,
                 "never-claimed",
                 :absent,
                 Fixture.create("never-claimed")
               )

      time(clock, 2_000)

      first = worker(store, [])
      assert {:ok, %{applied: 2}} = Recovery.sweep(first)
      :ok = stop_supervised!(Recovery)
      parent = self()

      wake = fn target ->
        send(parent, {:wake, target})
        {:error, :queue_unavailable}
      end

      allowed = fn
        :system, :resume, %{id: "lost", namespace: "tenant-a"} -> {:ok, "system"}
        :system, :resume, _ -> {:error, :denied}
      end

      restarted = worker(store, on_ready: wake, authorize: allowed)
      assert {:ok, %{applied: 0, rejected: 2}} = Recovery.sweep(restarted)
      assert {:ok, %{status: :ready, continuation: ref}} = Continuation.get(store, "lost")
      assert_received {:wake, %{namespace: "tenant-a", continuation: ^ref}}
      refute_received {:wake, _}

      assert {:ok, %{applied: 0, rejected: 2}} = Recovery.sweep(restarted)
      assert_received {:wake, %{namespace: "tenant-a", continuation: ^ref}}
      refute_received {:wake, _}
    end
  end

  for backend <- [nil, :inline, :segmented] do
    @tag backend: backend
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} concurrent sweepers authorize one read per candidate and confirm one receipt",
         %{store: store, clock: clock, table: table} do
      claimed = claim(store, "race")
      time(clock, 2_000)
      test = self()
      if table, do: Process.register(test, ClockRepo.Observer)

      auth = fn :system, :recover, target ->
        send(test, {:authorize, self(), target})

        receive do
          :proceed -> {:ok, "system"}
        end
      end

      first = worker(store, [authorize: auth], :first)
      second = worker(store, [authorize: auth], :second)
      one = Task.async(fn -> Recovery.sweep(first) end)
      two = Task.async(fn -> Recovery.sweep(second) end)

      assert_receive {:authorize, ^first, target}, 5_000
      assert_receive {:authorize, ^second, ^target}, 5_000
      assert %{id: "race", record: ^claimed, revision: 2, payload: %{}} = target

      if table do
        {:messages, messages} = Process.info(test, :messages)
        reads = for {:scan_sql, sql} <- messages, sql =~ " AS root WHERE root.key = $1", do: sql
        assert length(reads) == 2
      end

      send(first, :proceed)
      send(second, :proceed)

      counts = Enum.sort_by(Task.await_many([one, two]), fn {:ok, count} -> count.applied end)
      assert [{:ok, %{applied: 0, replayed: 1}}, {:ok, %{applied: 1, replayed: 0}}] = counts

      assert {:ok, %{status: :ready, revision: 3, record: %{"receipts" => receipts}}} =
               Continuation.get(store, "race", diagnostics: true)

      operation_id = target.operation_id

      assert [{^operation_id, %{"actor_id" => "system", "revision" => 3}}] =
               Enum.filter(receipts, fn {_, receipt} -> receipt["operation"] == "recover" end)
    end
  end

  test "Recovery authorizes a delegated timer with its child's definition and policy",
       %{store: store, clock: clock} do
    owner = self()
    id = "delegated-timer"
    at = 2_000
    cfg = config(store, id)
    child_definition = %{"id" => "timer-child", "version" => "1"}
    child_policy = %{"id" => "timer-policy", "version" => "1"}
    {child, _tool} = timer_agent(id, at, "private")

    refs =
      cfg
      |> Map.take([:model_ref, :model_codec])
      |> Map.merge(%{definition: child_definition, policy: child_policy})

    delegate = Coordination.delegation_tool(child, name: "delegate", continuation: refs)

    call = %Part.ToolCall{
      tool_name: "delegate",
      tool_call_id: "delegate",
      args: %{"prompt" => "go"}
    }

    root = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [delegate])

    assert {:ok, %{status: :paused}} = ExAgent.run(root, "wait", continuation: cfg)
    assert_received {:timer_tool, ^id}

    assert {:ok, [%Continuation.DeferredCall{kind: :timer, definition: ^child_definition} = item]} =
             Continuation.pending(store, id)

    time(clock, at)

    authorize = fn :system, :wake_timer, target ->
      send(owner, {:wake_target, target})

      if %{definition: child_definition, policy: child_policy} ==
           Map.take(target, [:definition, :policy]),
         do: {:ok, "clock"},
         else: {:error, :unauthorized}
    end

    recovery = worker(store, authorize: authorize)
    assert {:ok, counts} = Recovery.sweep(recovery)

    assert_received {:wake_target, target}

    assert %{
             definition: ^child_definition,
             policy: ^child_policy,
             tool_name: "wait_tool"
           } = target

    assert target.run_id == item.run_id
    assert target.revision == item.revision
    assert target.delegation_path == item.delegation_path
    assert counts.applied == 1
    assert {:ok, %{status: :ready, continuation: ref}} = Continuation.get(store, id)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(root, ref, continuation: cfg)
    refute_received {:timer_tool, ^id}
  end

  for backend <- [nil, :inline, :segmented] do
    @tag backend: backend, timers: true
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} the Store clock arbitrates a supplied result, erasure and two timer sweepers",
         %{store: store, clock: clock, table: table} do
      at = 2_000
      {agent, due} = pause_timer(store, "due", at)
      {_, early} = pause_timer(store, "early", at)
      {_, erased} = pause_timer(store, "erased", at, "erase-me")

      if unquote(backend) == :segmented do
        {:ok, encoded} = ExAgent.RuntimeIdentity.key(store.namespace, :agent, "due")

        assert %{rows: [[true]]} =
                 TestRepo.query!("SELECT segment_refs IS NOT NULL FROM #{table} WHERE key = $1", [
                   "agent:" <> encoded
                 ])
      end

      assert {:ok, %{items: entries}} = Retention.inventory(store, id: "erased")

      item =
        {:deferral, %{id: erased.deferral_id, kind: :timer, wake_at: at, run_id: erased.run_id}}

      assert item in entries
      refute inspect(entries) =~ "erase-me"
      assert {:ok, receipt} = Retention.erase(store, "erased", [])
      assert receipt[:journal] == :deleted and receipt[:tombstone] == :sealed
      assert {:ok, %{items: []}} = Retention.inventory(store, id: "erased")

      time(clock, at - 1)
      assert {:ok, %{items: [], now: 1_999}} = Store.scan_recovery(store, 10, nil)

      auth = [
        tool: hd(agent.tools),
        actor: :host,
        authorize: fn :host, :supply_result, _ -> {:ok, "host"} end
      ]

      supply = fn call ->
        Continuation.supply_result(store, call, {:succeeded, "signal"}, auth)
      end

      assert {:error, {:invalid_result, :input_not_supported}} =
               Continuation.supply_result(store, early, {:input, %{}}, auth)

      assert {:ok, %{status: :approved, replayed: false}} = supply.(early)
      time(clock, at)

      assert {:ok, %{items: [%{id: "due", status: :pending, wake_at: ^at}], now: ^at}} =
               Store.scan_recovery(store, 10, nil)

      assert {:ok, %{replayed: true}} = supply.(early)

      test = self()

      allow = fn
        :system, :wake_timer, %{wake_at: ^at, effect_id: id} ->
          send(test, {:timer, self(), id})
          receive do: (:go -> {:ok, "clock"})

        :system, :resume, %{id: "due"} ->
          {:ok, "clock"}
      end

      on_ready = fn delivery ->
        send(test, {:ready, delivery})
        :ok
      end

      opts = [authorize: allow, on_ready: on_ready]
      first = worker(store, opts, :first)
      second = worker(store, opts, :second)
      sweeps = for worker <- [first, second], do: Task.async(fn -> Recovery.sweep(worker) end)
      id = due.deferral_id
      assert_receive {:timer, _, ^id}, 5_000
      assert_receive {:timer, _, ^id}, 5_000
      assert {:error, :timer_due} = supply.(due)
      Enum.each([first, second], &send(&1, :go))

      assert [
               {:ok, %{applied: 0, woken: 0, replayed: 1}},
               {:ok, %{applied: 1, woken: 1, replayed: 0}}
             ] =
               Enum.sort_by(Task.await_many(sweeps), fn {:ok, count} -> count.woken end)

      assert {:ok, %{status: :ready, continuation: ref, record: record}} =
               Continuation.get(store, "due", diagnostics: true)

      assert_received {:ready, %{kind: :agent, continuation: ^ref}}
      refute_received {:ready, _}
      receipts = Map.values(record["receipts"])
      assert Enum.count(receipts, &(&1["operation"] == "wake_timer")) == 1

      restarted = worker(store, [on_ready: on_ready], :restarted)
      assert {:ok, %{applied: 0, replayed: 0, woken: 1}} = Recovery.sweep(restarted)
      assert_received {:ready, %{continuation: ^ref}}
      assert {:ok, %{record: ^record}} = Continuation.get(store, "due", diagnostics: true)
      assert {:error, :decision_conflict} = supply.(due)

      assert {:ok, %{output: "timer result accepted"}} =
               ExAgent.resume(agent, ref, continuation: config(store, "due"))

      assert {:ok, %{applied: 0, woken: 0}} = Recovery.sweep(restarted)
      refute_received {:ready, _}
      refute_received {:timer_tool, "due"}
      assert {:error, :not_found} = Continuation.get(store, "erased")
    end

    @tag backend: backend, timers: true
    if backend, do: @tag(:postgres)

    test "#{backend || :ets} recovery pagination merges a timer and a lease at the same horizon",
         %{store: store, clock: clock} do
      at = 2_000
      pause_timer(store, "timer", at)
      claim(store, "lease", at)
      time(clock, at)

      assert {:ok, %{items: [first], cursor: cursor}} = Store.scan_recovery(store, 1, nil)
      assert is_binary(cursor)
      assert {:ok, %{items: [second], cursor: nil}} = Store.scan_recovery(store, 1, cursor)
      assert Enum.sort([first.status, second.status]) == [:claimed, :pending]
    end
  end

  @tag :postgres
  @tag backend: :inline, timers: true
  test "a missing timer index reports stranded waits while recovering other claims",
       %{store: store, table: table, clock: clock, adapter: adapter} do
    pause_timer(store, "timer", 2_000)
    claim(store, "claim")

    for sql <- Store.Postgres.migration_sql(:down, version: 7, table: table),
        do: TestRepo.query!(sql)

    issue = %{reason: :store_migration_required, version: 7}

    assert {:ok, %{items: [], issues: [^issue]}} = Store.scan_recovery(store, 10, nil)

    assert {:ok, %{items: [], issues: []}} =
             adapter |> Store.scoped("other-tenant") |> Store.scan_recovery(10, nil)

    report = ExAgent.Mix.Doctor.report(:exagent, store: adapter, check_recovery: true)

    doctor_issue = Map.put(issue, :unified_version, 1)

    assert %{status: :missing, details: ^doctor_issue} =
             Enum.find(report.checks, &(&1.id == "store.recovery"))

    time(clock, 2_000)

    assert {:ok, %{items: [%{id: "claim"}], issues: [^issue]}} =
             Store.scan_recovery(store, 1, nil)

    assert {:ok, %{applied: 1, rejected: 1, issues: [^issue]}} =
             Recovery.sweep(worker(store, []))

    assert {:ok, %{status: :ready}} = Continuation.get(store, "claim")
    assert {:ok, %{status: :pending}} = Continuation.get(store, "timer")

    for sql <- Store.Postgres.migration_sql(:up, version: 7, table: table),
        do: TestRepo.query!(sql)

    assert {:ok, %{applied: 1}} = Recovery.sweep(worker(store, [], :restored_index))
    assert {:ok, %{status: :ready}} = Continuation.get(store, "timer")
  end

  @tag :postgres
  @tag backend: :inline
  test "a deferral-capable PostgreSQL run checks Store SQL 7 before starting",
       %{store: store, table: table} do
    {agent, _tool} = timer_agent("preflight", 2_000, "private")

    assert {:error, %{reason: {:store_migration_required, 7}}} =
             ExAgent.run(agent, "Wait", continuation: config(store, "preflight"))

    refute_received {:timer_tool, "preflight"}
    assert {:error, :not_found} = Continuation.get(store, "preflight")

    for sql <- Store.Postgres.migration_sql(:up, version: 7, table: table),
        do: TestRepo.query!(sql)

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "Wait", continuation: config(store, "preflight"))

    assert_receive {:timer_tool, "preflight"}
  end

  @tag :postgres
  @tag backend: :inline, timers: true
  test "reconciliation checks the index before publishing a newly pending timer",
       %{store: store, table: table, clock: clock} do
    {_, timer} = timer_agent("reconcile", 2_000, "private")

    write =
      Tool.new(
        name: "write",
        concurrency: :exclusive,
        call: fn _, _ -> {:unknown, :lost_reply} end
      )

    calls =
      for tool <- [timer, write],
          do: %Part.ToolCall{tool_name: tool.name, tool_call_id: tool.name, args: %{}}

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}]}, tools: [timer, write])

    assert {:error, %ExAgent.RunError{}} =
             ExAgent.run(agent, "Start", continuation: config(store, "run"))

    assert_received {:timer_tool, "reconcile"}

    assert {:ok,
            %{status: :uncertain, effects: effects, revision: revision, record_id: record_id}} =
             Continuation.get(store, "run")

    assert %{effect_id: effect_id} = Enum.find(effects, &(&1.tool_name == "write"))

    for sql <- Store.Postgres.migration_sql(:down, version: 7, table: table),
        do: TestRepo.query!(sql)

    reconcile = fn ->
      Continuation.reconcile(store, "run", effect_id, %{"status" => "failed", "data" => "closed"},
        actor: :host,
        authorize: fn :host, :reconcile, _ -> {:ok, "operator"} end,
        revision: revision,
        record_id: record_id,
        operation_id: "reconcile"
      )
    end

    assert {:error, {:store_migration_required, 7}} = reconcile.()
    assert {:ok, %{status: :uncertain, revision: ^revision}} = Continuation.get(store, "run")

    for sql <- Store.Postgres.migration_sql(:up, version: 7, table: table),
        do: TestRepo.query!(sql)

    assert {:ok, %{status: :pending, pending: 1}} = reconcile.()
    time(clock, 2_000)

    assert {:ok, %{items: [%{id: "run", wake_at: 2_000}], issues: []}} =
             Store.scan_recovery(store, 10, nil)
  end

  test "scheduled recovery reports fresh mutations without run content", %{
    store: store,
    clock: clock
  } do
    claim(store, "scheduled")
    time(clock, 2_000)
    event = [:exagent, :continuation, :recovery]
    id = make_ref()
    on_exit(fn -> :telemetry.detach(id) end)

    assert :ok =
             :telemetry.attach(
               id,
               event,
               fn _, counts, metadata, test -> send(test, {:recovery, counts, metadata}) end,
               self()
             )

    worker(store, interval_ms: 10)
    assert_receive {:recovery, %{count: 1}, metadata}, 5_000
    assert metadata == %{operation: :recover, status: :applied}
    assert {:ok, %{status: :ready}} = Continuation.get(store, "scheduled")
  end

  test "a timer commit counts independently of a rejected resume delivery", %{
    store: store,
    clock: clock
  } do
    pause_timer(store, "due", 2_000)
    time(clock, 2_000)
    id = make_ref()
    on_exit(fn -> :telemetry.detach(id) end)

    assert :ok =
             :telemetry.attach(
               id,
               [:exagent, :continuation, :recovery],
               fn _, counts, metadata, test -> send(test, {:recovery, counts, metadata}) end,
               self()
             )

    recovery =
      worker(store,
        authorize: fn
          :system, :wake_timer, _ -> {:ok, "clock"}
          :system, :resume, _ -> {:error, :unauthorized}
        end,
        on_ready: fn _ -> flunk("unauthorized delivery") end
      )

    assert {:ok, %{applied: 1, rejected: 1, replayed: 0, woken: 0}} = Recovery.sweep(recovery)
    assert_received {:recovery, %{count: 1}, %{operation: :wake_timer, status: :applied}}
    assert_received {:recovery, %{count: 1}, %{operation: :resume, status: :rejected}}
    assert {:ok, %{status: :ready, continuation: ref}} = Continuation.get(store, "due")

    parent = self()

    restarted =
      worker(
        store,
        [
          authorize: fn :system, :resume, %{revision: revision} when revision == ref.revision ->
            {:ok, "clock"}
          end,
          on_ready: fn %{continuation: reference} ->
            send(parent, {:ready, reference})
            :ok
          end
        ],
        :restarted
      )

    assert {:ok, %{applied: 0, replayed: 0, rejected: 0, woken: 1}} = Recovery.sweep(restarted)
    assert_received {:ready, ^ref}
    assert_received {:recovery, %{count: 1}, %{operation: :resume, status: :woken}}
    refute_received {:recovery, _, %{operation: :wake_timer}}
  end

  test "model decisions can cancel, reconcile or authorize a new attempt without dispatch",
       %{store: store, clock: clock} do
    test = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(test, {:effect, self()})

          receive do
            :finish -> "answer"
          end
        end
      ]
    }

    agent = ExAgent.new(model: model)
    ids = ["cancel", "confirm", "retry", "leave"]

    for id <- ids do
      interrupt(fn -> ExAgent.run(agent, "input", continuation: config(store, id)) end)
    end

    time(clock, 61_000)

    worker =
      worker(store,
        policy:
          policy(fn run ->
            assert [effect] = run.effects
            config = config(store, run.id)
            opts = [agent: agent, continuation: config]
            binding = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
            catalog = Catalog.new([{binding.definition, agent, binding}])

            case run.id do
              "cancel" ->
                :cancel

              "confirm" ->
                response = %Response{
                  finish_reason: :stop,
                  parts: [%Part.Text{content: "confirmed"}],
                  usage: %Usage{input_tokens: 2, output_tokens: 1}
                }

                {:reconcile_model, effect.effect_id,
                 %{response: response, model_data: %{"index" => 1}}, [catalog: catalog]}

              "retry" ->
                {:retry_effect, effect.effect_id,
                 [catalog: catalog, accept_duplicate_risk: true, idempotency_key: "model-key"]}

              "leave" ->
                {:retry_effect, effect.effect_id, opts ++ [idempotency_key: "model-key"]}
            end
          end)
      )

    assert {:ok, %{applied: 4}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 3, rejected: 1}} = Recovery.sweep(worker)

    assert {:ok, %{status: :cancelled, effects: [%{kind: :model, state: :uncertain}]}} =
             Continuation.get(store, "cancel")

    assert {:ok, %{status: :ready, effects: [%{kind: :model, state: :confirmed}]}} =
             Continuation.get(store, "confirm")

    assert {:ok, %{status: :ready, effects: [%{kind: :model, state: :retired}]}} =
             Continuation.get(store, "retry")

    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "leave")
    refute_received {:effect, _}
  end

  test "a read may retry, and a write needs its lookup even with duplicate-risk acceptance",
       %{store: store, clock: clock} do
    test = self()

    fixtures =
      for {id, class, lookup} <- [
            {"read", :read, nil},
            {"write", :write, fn key -> confirm_write(test, key) end},
            {"manual", :write, nil}
          ],
          into: %{} do
        attempt = :atomics.new(1, [])

        tool =
          Tool.new(
            name: "effect",
            effect: class,
            reconcile: lookup,
            call: fn ctx, _args ->
              attempt = :atomics.add_get(attempt, 1, 1)
              send(test, {:dispatch, id, attempt, ctx.idempotency_key})

              if attempt == 1 do
                send(test, {:effect, self()})

                receive do
                  :finish -> :ok
                end
              end

              "executed"
            end
          )

        call = %Part.ToolCall{tool_name: "effect", tool_call_id: "effect", args: %{}}
        agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
        interrupt(fn -> ExAgent.run(agent, "input", continuation: config(store, id)) end)
        {id, {tool, agent}}
      end

    {write, _} = fixtures["write"]
    assert_received {:dispatch, "read", 1, read_key}
    assert_received {:dispatch, "write", 1, write_key}
    assert_received {:dispatch, "manual", 1, _}
    time(clock, 61_000)
    lookup? = :atomics.new(1, [])

    worker =
      worker(store,
        on_ready: fn %{continuation: ref} ->
          send(test, {:ready, ref})
          :ok
        end,
        policy:
          policy(fn run ->
            effect = Enum.find(run.effects, &(&1.kind == :tool))

            case {run.id, :atomics.get(lookup?, 1)} do
              {"read", _} -> {:retry_effect, effect.effect_id, []}
              {"write", 1} -> {:reconcile_tool, effect.effect_id, write}
              {"manual", 1} -> :leave
              {_, 0} -> {:retry_effect, effect.effect_id, accept_duplicate_risk: true}
            end
          end)
      )

    assert {:ok, %{applied: 3}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 1, rejected: 2}} = Recovery.sweep(worker)
    assert {:ok, %{status: :ready, continuation: reference}} = Continuation.get(store, "read")
    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "write")
    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "manual")
    refute_received {:lookup, _}
    refute_received {:dispatch, _, _, _}

    :atomics.put(lookup?, 1, 1)
    assert {:ok, %{applied: 1, left: 1, woken: 1}} = Recovery.sweep(worker)
    assert_received {:ready, ^reference}
    assert_received {:lookup, ^write_key}
    assert {:ok, %{status: :ready, continuation: reconciled}} = Continuation.get(store, "write")
    assert {:ok, %{woken: 2}} = Recovery.sweep(worker)
    assert_received {:ready, ^reconciled}
    refute_received {:dispatch, _, _, _}

    {_, agent} = fixtures["read"]

    assert {:ok, %{output: "done"}} =
             ExAgent.resume(agent, reference, continuation: config(store, "read"))

    assert_received {:dispatch, "read", 2, ^read_key}
    refute_received {:dispatch, _, _, _}
  end

  test "the built-in policy closes model-only uncertainty, keeping the intent",
       %{store: store, clock: clock} do
    test = self()

    agent =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(test, {:effect, self()})
              receive do: (:finish -> "unexpected")
            end
          ]
        }
      )

    interrupt(fn -> ExAgent.run(agent, "input", continuation: config(store, "default-model")) end)
    time(clock, 61_000)

    recovery =
      start_supervised!(
        {Recovery,
         store: store,
         actor: :system,
         authorize: fn :system, operation, _ ->
           send(test, {:authorized, operation})
           {:ok, "system"}
         end}
      )

    assert {:ok, %{applied: 1}} = Recovery.sweep(recovery)
    assert_received {:authorized, :recover}
    assert {:ok, %{applied: 1}} = Recovery.sweep(recovery)
    assert_received {:authorized, :cancel}

    assert {:ok, %{status: :cancelled, effects: [%{kind: :model, state: :uncertain}]}} =
             Continuation.get(store, "default-model")

    refute_received {:effect, _}
  end

  test "the built-in policy resolves model retries and write lookups from exact catalogue entries",
       %{store: store, clock: clock} do
    test = self()

    suspend = fn ->
      send(test, {:effect, self()})
      receive do: (:finish -> "done")
    end

    model_agent = ExAgent.new(model: %Test{script: [fn _, _ -> suspend.() end]})
    model_config = config(store, "catalog-model")
    write_config = put_in(config(store, "catalog-write"), [:definition, "version"], "2")

    tool =
      Tool.new(
        name: "write",
        call: fn _, _ -> suspend.() end,
        reconcile: fn key -> confirm_write(test, key) end
      )

    call = %Part.ToolCall{tool_name: "write", tool_call_id: "write", args: %{}}

    write_agent =
      ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])

    for {agent, config} <- [{model_agent, model_config}, {write_agent, write_config}] do
      interrupt(fn -> ExAgent.run(agent, "input", continuation: config) end)
    end

    entries =
      for {agent, config} <- [{model_agent, model_config}, {write_agent, write_config}] do
        {config.definition, agent,
         Map.take(config, [:definition, :policy, :model_ref, :model_codec])}
      end

    catalog = Catalog.new(entries)
    time(clock, 61_000)

    worker =
      worker(store, policy: Policy.default(model: {:retry, catalog}, resolve_tool: catalog))

    assert {:ok, %{applied: 2}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 2}} = Recovery.sweep(worker)

    assert {:ok, %{status: :ready, effects: [%{state: :retired}]}} =
             Continuation.get(store, "catalog-model")

    assert {:ok, %{status: :ready}} = Continuation.get(store, "catalog-write")
    assert_received {:lookup, _}
    refute_received {:effect, _}
  end

  test "custom policies own the decision function", %{store: store} do
    opts = [store: store, actor: :system, authorize: fn _, _, _ -> {:ok, "system"} end]

    assert_raise ArgumentError, ~r/:decide/, fn ->
      Recovery.start_link(opts ++ [decide: fn _ -> :leave end])
    end

    assert_raise ArgumentError, ~r/:policy/, fn ->
      Recovery.start_link(opts ++ [policy: %{"id" => "custom", "version" => "1"}])
    end
  end

  defp confirm_write(test, key) do
    send(test, {:lookup, key})
    {:confirmed, %{"status" => "succeeded", "data" => "from the service"}}
  end

  defp pause_timer(store, id, at, secret \\ "private") do
    {agent, _tool} = timer_agent(id, at, secret)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "wait", continuation: config(store, id))
    assert_receive {:timer_tool, ^id}

    assert {:ok, [%Continuation.DeferredCall{kind: :timer, wake_at: ^at} = call]} =
             Continuation.pending(store, id)

    {agent, call}
  end

  defp timer_agent(id, at, secret) do
    test = self()

    tool =
      Tool.new(
        name: "wait_tool",
        takes_ctx: false,
        requires_deferral: true,
        call: fn _ ->
          send(test, {:timer_tool, id})
          {:defer, %{"private" => secret}, wake_at: at, kind: :timer}
        end
      )

    model = %Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: tool.name, tool_call_id: "call", args: %{}}]},
        fn messages, _ ->
          assert [%Part.ToolReturn{status: :not_executed, content: "The deferred timer elapsed."}] =
                   for(%Part.ToolReturn{} = part <- ExAgent.Message.parts(messages), do: part)

          "timer result accepted"
        end
      ]
    }

    {ExAgent.new(model: model, tools: [tool]), tool}
  end

  defp interrupt(fun) do
    {root, monitor} = spawn_monitor(fun)
    on_exit(fn -> if Process.alive?(root), do: Process.exit(root, :kill) end)
    assert_receive {:effect, worker}, 5_000
    worker_monitor = Process.monitor(worker)
    Process.exit(root, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^root, :killed}, 5_000
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}, 5_000
  end

  defp config(store, id) do
    %{
      store: store,
      id: id,
      durability: Store.capabilities(store).durability,
      definition: %{"id" => "fixture", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
      },
      expires_at: nil,
      lease_ms: 60_000
    }
  end

  defp worker(store, overrides, id \\ Recovery) do
    defaults = [
      store: store,
      actor: :system,
      authorize: fn :system, _, _ -> {:ok, "system"} end,
      policy: policy(fn _ -> :leave end),
      interval_ms: 60_000
    ]

    start_supervised!({Recovery, Keyword.merge(defaults, overrides)}, id: id)
  end

  defp policy(decide), do: Policy.new(%{"id" => "test", "version" => "1"}, decide)

  defp time(clock, ms), do: Agent.update(clock, fn _ -> ms end)

  defp claim(store, id, until_ms \\ 2_000) do
    create =
      put_in(Fixture.create(id), ~w(payload snapshot metadata), %{
        "fixture" => String.duplicate("x", 2_500)
      })

    assert {:ok, _} = Store.transition(store, :agent, id, :absent, create)

    assert {:ok, %{record: record}} =
             Store.transition(store, :agent, id, 1, Fixture.claim(until_ms))

    record
  end
end
