defmodule ExAgent.ContinuationLeaseTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Continuation,
    Event,
    PubSub,
    RequestError,
    RunError,
    Server,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Continuation.{Checkpoint, Lease, Transition, Writer}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @lease 1_200
  @offset 3_000
  @wait 8_000

  for {repo, offset} <- [{AheadRepo, @offset}, {BehindRepo, -@offset}] do
    defmodule repo do
      @offset offset

      # Keep Ecto transactions and PostgreSQL's clock reads real. Only the
      # SQL time expression is displaced for these dedicated test tables.
      def query(sql, params, opts \\ []) do
        sql =
          String.replace(
            sql,
            "clock_timestamp()",
            "(pg_catalog.clock_timestamp() + interval '#{@offset} milliseconds')"
          )

        TestRepo.query(sql, params, opts)
      end

      defdelegate transaction(fun, opts), to: TestRepo
      defdelegate rollback(reason), to: TestRepo
    end
  end

  defmodule ObservedRepo do
    def query(sql, params, opts \\ []) do
      observer = Process.get(__MODULE__)
      if observer, do: observer.(:before, sql)
      result = TestRepo.query(sql, params, opts)
      if observer, do: observer.(:after, sql)
      result
    end

    defdelegate transaction(fun, opts), to: TestRepo
    defdelegate rollback(reason), to: TestRepo
  end

  defmodule FaultStore do
    def capabilities({table, _}), do: Store.ETS.capabilities(table)
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)
    def scan_records({table, _}, ns, query), do: Store.ETS.scan_records(table, ns, query)

    def transition({table, observer}, key, revision, %{"operation" => "renew_lease"} = command)
        when is_pid(observer) do
      {:ok, _} = Store.ETS.transition(table, key, revision, command)
      send(observer, :renewal_committed)
      {:error, :ack_lost}
    end

    def transition(
          {table, {:failed_renewals, observer, mode, attempts}},
          key,
          revision,
          %{"operation" => "renew_lease", "payload" => %{"lease_until" => horizon}} = command
        ) do
      reply =
        if :atomics.add_get(attempts, 1, 1) == 1 or mode == :always,
          do: {:error, :unavailable},
          else: Store.ETS.transition(table, key, revision, command)

      send(observer, {:renewal, horizon, reply})
      reply
    end

    def transition(
          {table, {:delayed_renewal, observer}},
          key,
          revision,
          %{"operation" => "renew_lease"} = command
        ) do
      {:ok, %{lease_until: horizon}} = reply = Store.ETS.transition(table, key, revision, command)
      send(observer, {:renewal_ack_held, self(), horizon})

      receive do
        :deliver_ack -> reply
      end
    end

    def transition(
          {table, {:delayed_claim, observer}},
          key,
          revision,
          %{"operation" => "claim"} = command
        ) do
      send(observer, {:claim_sent, self()})

      receive do
        :grant_claim -> Store.ETS.transition(table, key, revision, command)
      end
    end

    def transition(
          {table, {:tool_ack, observer}},
          key,
          revision,
          %{"operation" => "begin_effect", "payload" => %{"intent" => %{"kind" => "tool"}}} = cmd
        ) do
      {:ok, _} = reply = Store.ETS.transition(table, key, revision, cmd)
      send(observer, {:tool_intent_committed, self()})

      receive do
        :release_ack -> reply
      end
    end

    def transition({table, _}, key, revision, command),
      do: Store.ETS.transition(table, key, revision, command)
  end

  setup context do
    backend = Map.get(context, :backend, :ets)
    offset = Map.get(context, :clock_offset, 0)

    if backend == :ets do
      start_supervised!({Store.ETS, name: __MODULE__})

      if offset != 0 do
        :sys.replace_state(__MODULE__, fn {table, headers, _} ->
          {table, headers, fn -> System.system_time(:millisecond) + offset end}
        end)
      end

      store = Store.scoped({Store.ETS, __MODULE__}, "lease")
      %{store: store, config: config(store, :ephemeral), table: nil}
    else
      table = "lease_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      :ok = Store.Postgres.migrate(TestRepo, table)

      if backend == :segmented do
        for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
            do: TestRepo.query!(sql)
      end

      on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)

      repo =
        case offset do
          @offset -> AheadRepo
          0 -> Map.get(context, :repo, TestRepo)
          _ -> BehindRepo
        end

      store =
        Store.scoped(
          {Store.Postgres, {repo, table: table, segments: backend == :segmented}},
          "lease"
        )

      %{store: store, config: config(store, :durable), table: table}
    end
  end

  @tag :postgres
  @tag backend: :inline
  @tag repo: ObservedRepo
  test "a warm PostgreSQL renewal locks the subject fence and checks the schema in five statements",
       c do
    claimed = warm_lease(c.store, 10_000, 12_000)
    body = journal_rows(c.table)

    Process.put(ObservedRepo, fn
      :before, sql ->
        assert TestRepo.in_transaction?()
        send(self(), {:renewal_sql, sql})

      :after, _ ->
        :ok
    end)

    next = Lease.command(claimed, 15_000)

    assert {:ok, %{lease_until: until_ms, lease_remaining_ms: 15_000}} =
             Store.transition(c.store, :agent, "run", 2, next)

    Process.delete(ObservedRepo)

    assert_received {:renewal_sql, timeouts}
    assert timeouts =~ "statement_timeout"
    assert timeouts =~ "lock_timeout"
    assert_received {:renewal_sql, fence}
    assert fence == ~s(SELECT data FROM "#{c.table}" WHERE key = $1 FOR SHARE)
    assert_received {:renewal_sql, lock}
    assert lock =~ "FOR UPDATE"
    assert_received {:renewal_sql, read}
    assert read =~ "clock_timestamp()"
    assert read =~ "pg_catalog.pg_attribute"
    assert_received {:renewal_sql, upsert}
    assert upsert =~ "ON CONFLICT"
    refute_received {:renewal_sql, _}

    [drop_index | _] = Store.Postgres.migration_sql(:down, version: 4, table: c.table)
    TestRepo.query!(drop_index)
    renewed = Lease.put_until(claimed, until_ms)

    assert {:error, {:store_migration_required, 4}} =
             Store.transition(c.store, :agent, "run", 2, Lease.command(renewed, 20_000))

    assert {:ok, ^renewed} = Store.load_record(c.store, :agent, "run")
    assert journal_rows(c.table) == body
    assert lease_rows(c.table) == 1
  end

  @tag :postgres
  @tag backend: :segmented
  @tag repo: ObservedRepo
  test "a waiting PostgreSQL renewal sees the projection committed under the root lock", c do
    claimed = warm_lease(c.store, 10_000, 12_000)
    command = Lease.command(claimed, 20_000)
    parent = self()

    winner =
      Task.async(fn ->
        hold_after_query(parent, "ON CONFLICT")
        Store.transition(c.store, :agent, "run", 2, command)
      end)

    winner_pid = winner.pid
    assert_receive {:held_renewal, ^winner_pid}, @wait

    waiter =
      Task.async(fn ->
        Process.put(ObservedRepo, fn
          :before, sql ->
            if sql =~ "FOR UPDATE" do
              [[pid]] = TestRepo.query!("SELECT pg_backend_pid()").rows
              send(parent, {:waiting_renewal, pid})
            end

          :after, _ ->
            :ok
        end)

        Store.transition(c.store, :agent, "run", 2, command)
      end)

    assert_receive {:waiting_renewal, backend_pid}, @wait
    await_renewal_lock(backend_pid, System.monotonic_time(:millisecond) + 2_000)
    send(winner.pid, :continue_renewal)

    assert {:ok, %{lease_until: until_ms}} = Task.await(winner, @wait)
    assert {:error, :conflict} = Task.await(waiter, @wait)
    assert {:ok, record} = Store.load_record(c.store, :agent, "run")
    assert record == Lease.put_until(claimed, until_ms)
  end

  @tag :postgres
  @tag backend: :inline
  @tag repo: ObservedRepo
  test "a warm PostgreSQL renewal rechecks expiry after acquiring the root lock", c do
    claimed = warm_lease(c.store, @lease, @lease * 2)
    command = Lease.command(claimed, 20_000)
    parent = self()

    task =
      Task.async(fn ->
        hold_after_query(parent, "FOR UPDATE")
        Store.transition(c.store, :agent, "run", 2, command)
      end)

    pid = task.pid
    assert_receive {:held_renewal, ^pid}, @wait
    wait_past(claimed["execution"]["lease_until"])
    send(pid, :continue_renewal)

    assert {:error, :lease_expired} = Task.await(task, @wait)
    assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")
  end

  test "a live writer staggers its first renewal and then schedules at the midpoint", c do
    observer = self()
    # Elixir emits send_after/3 or send_after/4 with empty options for a relative timer.
    timer = {:erlang, :send_after, :_}
    :erlang.trace_pattern(timer, true, [:local])
    on_exit(fn -> :erlang.trace_pattern(timer, false, [:local]) end)

    config =
      Map.put(c.config, :on_writer, fn writer ->
        :erlang.trace(writer, true, [:call, {:tracer, observer}])
        send(observer, {:writer, writer})
        :ok
      end)

    task = start_run(:agent, config, observer)
    assert_receive {:writer, writer}, @wait
    assert_receive {:in_model, model}, @wait

    assert_receive {:trace, ^writer, :call,
                    {:erlang, :send_after, [delay, ^writer, {:renew_lease, advance} | options]}}
                   when options in [[], [[]]],
                   @wait

    assert {:ok, %{record: record}} = details(c.store)
    identity = {record["record_id"], record["execution"]["attempt_id"]}
    assert advance == :erlang.phash2(identity, div(@lease, 8)) + 1
    assert delay in 1..(div(@lease, 2) - advance)

    assert_receive {:trace, ^writer, :call,
                    {:erlang, :send_after, [delay, ^writer, {:renew_lease, 0} | options]}}
                   when options in [[], [[]]],
                   @wait

    assert delay in 1..div(@lease, 2)
    send(model, :answer)
    assert {:ok, %{status: :succeeded}} = Task.await(task, @wait)
  end

  for backend <- [:ets, :inline, :segmented],
      offset <- [@offset, -@offset],
      target <- [:agent, Flow, Composition] do
    @tag :store_clock
    @tag backend: backend
    @tag clock_offset: offset
    @tag target: target
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(target)} on #{backend} grants and renews against its own clock (#{offset} ms)",
         c do
      duration = 2_000
      task = start_run(c.target, %{c.config | lease_ms: duration}, self())
      assert_receive {:in_model, model}, 3_000
      assert {:ok, first} = details(c.store)
      horizon = first.lease_until
      assert horizon == first.record["execution"]["lease_until"]
      assert {:ok, %{lease_until: ^horizon} = public} = Continuation.get(c.store, "run")
      refute Map.has_key?(public, :record)
      assert_in_delta horizon - first.record["updated_at"], duration, 250

      if c.backend == :segmented do
        assert [[true]] =
                 TestRepo.query!(
                   "SELECT EXISTS (SELECT FROM #{c.table} WHERE segment_refs IS NOT NULL)"
                 ).rows
      end

      body = journal_rows(c.table)
      wait_past(horizon - c.clock_offset)

      assert {:ok, renewed} = details(c.store)
      assert renewed.lease_until == renewed.record["execution"]["lease_until"]
      assert renewed.lease_until > horizon
      assert renewed.revision == first.revision
      assert renewed.record["receipts"] == first.record["receipts"]
      assert journal_rows(c.table) == body
      assert {:error, :invalid_transition} = recover(c.store, renewed)

      stale =
        renewed.record
        |> Lease.command(duration)
        |> update_in(["payload", "fence"], &(&1 + 1))

      assert {:error, :stale_owner} =
               Store.transition(c.store, :agent, "run", renewed.revision, stale)

      send(model, :answer)

      assert {:ok, %{status: :succeeded, output: "done", request_count: 1}} =
               Task.await(task, @wait)

      assert {:ok, %{status: :completed, lease_until: nil}} = Continuation.get(c.store, "run")
    end
  end

  for {backend, target} <- [{:ets, :agent}, {:inline, Flow}, {:segmented, Composition}] do
    @tag :store_clock
    @tag backend: backend
    @tag clock_offset: -@offset
    @tag target: target
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} evaluates and projects the earlier UTC cap using Store time", c do
      cap = System.system_time(:millisecond) - 400
      config = Map.merge(c.config, %{deadline_at: cap + 200, expires_at: cap, lease_ms: 2_000})
      task = start_run(c.target, config, self())
      assert_receive {:in_model, model}, 3_000

      assert {:ok, first} = details(c.store)
      assert first.record["execution"]["lease_until"] < cap
      wait_past(first.record["execution"]["lease_until"] - c.clock_offset)

      assert {:ok, renewed} = details(c.store)
      assert renewed.record["execution"]["lease_until"] == cap
      wait_past(cap - c.clock_offset)

      send(model, :answer)
      assert {:error, %RunError{reason: :deadline_exceeded}} = Task.await(task, @wait)
      assert {:ok, %{status: :uncertain}} = recover(c.store, renewed)
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag :store_clock
    @tag backend: backend
    @tag clock_offset: @offset
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} rejects a UTC cap that already passed according to the Store", c do
      cap = System.system_time(:millisecond) + 1_500
      task = start_run(:agent, %{c.config | expires_at: cap}, self())

      assert {:error, %RunError{reason: {:continuation_checkpoint_failed, :expired}}} =
               Task.await(task, @wait)

      refute_received {:in_model, _}
      assert {:error, :not_found} = details(c.store)
    end
  end

  @tag :store_clock
  test "a delayed claim acknowledgement cannot start a model after the local window", c do
    duration = 300
    store = Store.scoped({FaultStore, {__MODULE__, {:delayed_claim, self()}}}, "lease")
    task = start_run(:agent, %{c.config | store: store, lease_ms: duration}, self())
    assert_receive {:claim_sent, writer}, @wait
    Process.sleep(duration + 20)
    send(writer, :grant_claim)

    assert {:error,
            %RunError{
              reason: :continuation_lease_expired,
              partial: %{continuation_checkpoint: nil}
            }} = Task.await(task, @wait)

    refute_received {:in_model, _}

    assert {:ok, %{record: %{"execution" => %{"state" => "claimed"}}, effects: []}} =
             details(c.store)
  end

  @tag :store_clock
  test "an acknowledged renewal cannot restart the local window after delayed delivery", c do
    store = Store.scoped({FaultStore, {__MODULE__, {:delayed_renewal, self()}}}, "lease")
    task = start_run(:agent, %{c.config | store: store}, self())
    assert_receive {:in_model, model}, @wait
    assert_receive {:renewal_ack_held, writer, horizon}, @wait
    wait_past(horizon)
    send(writer, :deliver_ack)

    assert {:error, :continuation_lease_expired} = Writer.check_lease(writer)
    send(model, :answer)
    assert {:error, %RunError{reason: :continuation_lease_expired}} = Task.await(task, @wait)
    assert {:ok, %{status: :executing, effects: [%{kind: :model}]} = record} = details(c.store)
    assert {:ok, %{status: :uncertain}} = recover(c.store, record)
  end

  @tag :store_clock
  test "an absolute claim checkpoint still commits and replays its original receipt", c do
    assert {:ok, _} = Store.transition(c.store, :agent, "run", :absent, Fixture.create("run"))
    until_ms = System.system_time(:millisecond) + 20_000
    token = Checkpoint.token(c.store.namespace, "run", 1, Fixture.claim(until_ms))

    assert {:ok, %{record: claimed, replayed: false, receipt: receipt}} =
             Continuation.retry_checkpoint(c.store, token)

    assert claimed["execution"]["lease_until"] == until_ms
    assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")

    assert {:ok, %{record: ^claimed, receipt: ^receipt, replayed: true} = reply} =
             Continuation.retry_checkpoint(c.store, token)

    refute Map.has_key?(reply, :lease_remaining_ms)
  end

  @tag :store_clock
  test "a relative claim acknowledges the capped duration only on the fresh transition" do
    command = update_in(Fixture.claim(), ["payload"], &relative_claim(&1, 2_000))

    assert {:ok, %{lease_until: 3_200, lease_remaining_ms: 2_000}} =
             Transition.apply(Fixture.ready(), Fixture.key(), 1, command, 1_200)

    ready = put_in(Fixture.ready(), ["execution", "deadline_at"], 2_450)

    assert {:ok,
            %{
              record: claimed,
              receipt: receipt,
              replayed: false,
              lease_until: 2_450,
              lease_remaining_ms: 1_250
            }} = Transition.apply(ready, Fixture.key(), 1, command, 1_200)

    assert claimed["execution"]["lease_until"] == 2_450

    assert {:ok, %{record: ^claimed, receipt: ^receipt, replayed: true} = replay} =
             Transition.apply(claimed, Fixture.key(), 1, command, 2_451)

    refute Map.has_key?(replay, :lease_remaining_ms)

    for invalid <- [
          put_in(command, ["payload", "lease_ms"], 0),
          put_in(command, ["payload", "lease_until"], 2_000)
        ] do
      assert {:error, :invalid_command} =
               Transition.apply(ready, Fixture.key(), 1, invalid, 1_200)
    end
  end

  for backend <- [:inline, :segmented] do
    @tag :store_clock
    @tag :postgres
    @tag backend: backend
    @tag clock_offset: -@offset
    test "#{backend} bounds a renewal waiting on the SQL root by the Store horizon", c do
      assert {:ok, _} = Store.transition(c.store, :agent, "run", :absent, Fixture.create("run"))
      command = update_in(Fixture.claim(), ["payload"], &relative_claim(&1, @lease))

      assert {:ok, %{record: claimed, lease_until: horizon, lease_remaining_ms: @lease}} =
               Store.transition(c.store, :agent, "run", 1, command)

      assert lease_rows(c.table) == 1
      assert horizon < System.system_time(:millisecond)
      parent = self()

      lock =
        Task.async(fn ->
          TestRepo.transaction(fn ->
            assert %{rows: [[_]]} =
                     TestRepo.query!(
                       "SELECT key FROM #{c.table} WHERE key LIKE 'agent:%' FOR UPDATE"
                     )

            send(parent, {:root_locked, self()})

            receive do
              :unlock -> :released
            end
          end)
        end)

      assert_receive {:root_locked, worker}, @wait

      assert {:error, :lease_expired} =
               Store.transition(c.store, :agent, "run", 2, Lease.command(claimed, @lease))

      assert {:ok, %{rows: [[now]]}} =
               BehindRepo.query(
                 "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint",
                 []
               )

      assert now >= horizon
      send(worker, :unlock)
      assert {:ok, :released} = Task.await(lock, @wait)
      assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")
      assert lease_rows(c.table) == 1
    end
  end

  for backend <- [:ets, :inline, :segmented],
      target <- [:agent, :agent_stream, Flow, Composition] do
    @tag backend: backend
    @tag target: target
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(target)} on #{backend} completes a live request beyond the first lease", c do
      task = start_run(c.target, c.config, self())
      assert_receive {:in_model, model}, @wait
      assert {:ok, first} = details(c.store)
      body = journal_rows(c.table)
      wait_past(first.record["execution"]["lease_until"])

      assert Task.yield(task, 0) == nil
      assert {:ok, renewed} = details(c.store)
      assert renewed.status == :executing
      assert renewed.continuation == first.continuation
      assert renewed.record["receipts"] == first.record["receipts"]
      assert renewed.record["execution"]["lease_until"] > System.system_time(:millisecond)
      assert {:error, :invalid_transition} = recover(c.store, renewed)
      assert journal_rows(c.table) == body
      command = Lease.command(renewed.record, @lease)
      wrong_fence = update_in(command, ["payload", "fence"], &(&1 + 1))

      assert {:error, :stale_owner} =
               Store.transition(c.store, :agent, "run", renewed.revision, wrong_fence)

      if c.table do
        {mod, cfg} = c.store.store

        assert {:ok, %{records: [record]}} =
                 mod.scan_records(cfg, c.store.namespace, %{limit: 10})

        assert record["execution"]["lease_until"] >= renewed.record["execution"]["lease_until"]
      end

      send(model, :answer)

      assert {:ok, %{status: :succeeded, output: "done", request_count: 1}} =
               Task.await(task, @wait)

      refute_received {:in_model, _}
      assert lease_rows(c.table) == 0
    end
  end

  for target <- [:agent, Flow, Composition] do
    @tag target: target
    test "#{inspect(target)} reports a lost renewal acknowledgement and leaves its intent unconfirmed",
         c do
      faulty = Store.scoped({FaultStore, {__MODULE__, self()}}, "lease")
      task = start_run(c.target, %{c.config | store: faulty}, self())
      assert_receive {:in_model, model}, @wait
      assert_receive :renewal_committed, @wait

      send(model, :answer)

      assert {:error,
              %RunError{
                reason: :continuation_lease_unconfirmed,
                hint: :recover_continuation_lease,
                partial: %{continuation_checkpoint: nil}
              }} = Task.await(task, @wait)

      assert {:ok, %{status: :executing, effects: [%{kind: :model}]} = held} = details(c.store)
      expires = held.record["execution"]["lease_until"]
      wait_past(expires)
      assert {:ok, %{status: :uncertain}} = recover(c.store, held)
      refute_received {:in_model, _}
    end
  end

  for mode <- [:once, :always] do
    @tag mode: mode
    test "Server recovery when renewal is rejected #{mode}", c do
      owner = self()
      attempts = :atomics.new(1, [])
      store = {FaultStore, {__MODULE__, {:failed_renewals, owner, c.mode, attempts}}}
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("run", "lease"))

      route = fn messages, settings ->
        if Enum.any?(
             ExAgent.Message.parts(messages),
             &match?(%ExAgent.Message.Part.User{content: "queued"}, &1)
           ) do
          "next"
        else
          holding_request(owner, "done").(messages, settings)
        end
      end

      server =
        start_supervised!(
          {Server,
           agent: ExAgent.new(model: %Test{script: [route, route]}),
           agent_id: "run",
           namespace: "lease",
           store: store,
           pubsub: :local,
           continuation: Map.drop(c.config, [:id, :store])}
        )

      assert {:ok, %{run_id: run}} = Server.send_message(server, "interrupted")
      assert_receive {:in_model, model}, @wait
      assert {:ok, %{run_id: next}} = Server.send_message(server, "queued")

      assert_receive {:renewal, horizon, {:error, :unavailable}}, @wait

      case c.mode do
        :once ->
          assert_receive {:renewal, ^horizon, {:ok, %{lease_until: extended}}}, @wait
          assert extended > horizon
          send(model, :answer)
          assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, @wait

        :always ->
          assert_receive {:renewal, ^horizon, {:error, :unavailable}}, @wait
          wait_past(horizon)
          send(model, :answer)

          assert_receive {:exagent_event,
                          %Event{
                            type: :run_failed,
                            run_id: ^run,
                            payload: %{reason: "continuation_lease_expired"}
                          }},
                         @wait

          assert {:ok, %{status: :blocked}} = Server.health(server)

          assert {:ok,
                  %{status: :executing, record: %{"execution" => %{"lease_until" => ^horizon}}}} =
                   Server.continuation(server, diagnostics: true)

          refute_received {:exagent_event, %Event{type: :run_started, run_id: ^next}}
          assert :ok = Server.abort(server)

          assert_receive {:exagent_event,
                          %Event{
                            type: :server_request_cancelled,
                            run_id: ^run,
                            payload: %{status: :cancelled, persistence: %{status: :confirmed}}
                          }}
      end

      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, @wait
      assert {:ok, %{status: :idle}} = Server.health(server)
      refute_received {:in_model, _}
    end
  end

  test "a suspended writer cannot extend an expired lease or confirm the model response", c do
    observer = self()

    config =
      Map.put(c.config, :on_writer, fn writer ->
        send(observer, {:writer, writer})
        :ok
      end)

    task = start_run(:agent, config, observer)
    assert_receive {:writer, writer}, @wait
    assert_receive {:in_model, model}, @wait
    assert {:ok, first} = details(c.store)

    :sys.suspend(writer)

    try do
      wait_past(first.record["execution"]["lease_until"])
    after
      :sys.resume(writer)
    end

    send(model, :answer)

    assert {:error,
            %RunError{reason: :continuation_lease_expired, hint: :recover_continuation_lease}} =
             Task.await(task, @wait)

    assert {:ok, ^first} = details(c.store)
    assert {:ok, %{status: :uncertain}} = recover(c.store, first)
  end

  test "a fallback without quotas rechecks the lease before the next physical request", c do
    observer = self()

    bad_response =
      Test.stream(
        [],
        {:error, %RequestError{provider: :test, status: 503, reason: :service_unavailable}}
      )

    first = %Test{script: [holding_request(observer, bad_response)]}

    second = %Test{
      script: [
        fn _, _ ->
          send(observer, :unexpected_fallback)
          "late"
        end
      ]
    }

    agent = ExAgent.new(model: Fallback.new(models: [first, second], max_retries: 0))

    config = %{
      c.config
      | store: Store.scoped({FaultStore, {__MODULE__, observer}}, "lease"),
        model_codec: %{
          dump: fn fallback -> {:ok, %{"indices" => Enum.map(fallback.models, & &1.index)}} end,
          load: fn model, _ -> {:ok, model} end
        }
    }

    config =
      Map.put(config, :on_writer, fn writer ->
        send(observer, {:writer, writer})
        :ok
      end)

    task = Task.async(fn -> execute(:agent, config, agent) end)
    assert_receive {:writer, writer}, @wait
    assert_receive {:in_model, model}, @wait
    assert_receive :renewal_committed, @wait
    assert {:error, :continuation_lease_unconfirmed} = Writer.check_lease(writer)
    send(model, :answer)

    assert {:error, %RunError{reason: :continuation_lease_unconfirmed}} = Task.await(task, @wait)
    refute_received :unexpected_fallback
  end

  test "a tool intent ACK arriving after the lease cannot authorize its callable", c do
    observer = self()

    tool =
      Tool.new(
        name: "effect",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(observer, :unexpected_tool)
          "late"
        end
      )

    call = %ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "second"]}, tools: [tool])
    fault = Store.scoped({FaultStore, {__MODULE__, {:tool_ack, observer}}}, "lease")
    task = Task.async(fn -> execute(:agent, %{c.config | store: fault}, agent) end)
    assert_receive {:tool_intent_committed, writer}, @wait
    assert {:ok, admitted} = details(c.store)
    wait_past(admitted.record["execution"]["lease_until"])
    send(writer, :release_ack)

    assert {:error, %RunError{reason: :continuation_lease_expired}} = Task.await(task, @wait)
    refute_received :unexpected_tool
    assert {:ok, %{status: :uncertain}} = recover(c.store, admitted)
  end

  test "an owner killed after renewal leaves exactly one unresolved request", c do
    observer = self()

    config =
      Map.put(c.config, :on_writer, fn writer ->
        send(observer, {:writer, writer})
        :ok
      end)

    task = start_run(:agent, config, observer)
    Process.unlink(task.pid)
    assert_receive {:writer, writer}, @wait
    assert_receive {:in_model, _}, @wait
    monitor = Process.monitor(writer)
    assert {:ok, first} = details(c.store)
    first_until = first.record["execution"]["lease_until"]
    wait_past(first_until)

    Process.exit(task.pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^writer, _}
    assert {:ok, stopped} = details(c.store)
    assert stopped.record["execution"]["lease_until"] > first_until
    wait_past(stopped.record["execution"]["lease_until"])
    assert {:ok, ^stopped} = details(c.store)
    assert {:ok, %{status: :uncertain}} = recover(c.store, stopped)
    assert {:ok, %{effects: [%{kind: :model, state: :uncertain}]}} = details(c.store)
  end

  test "the claim cap preserves the real deadline beyond the first lease", c do
    config = Map.put(c.config, :deadline_at, System.system_time(:millisecond) + 1_700)
    task = start_run(:agent, config, self())
    assert_receive {:in_model, model}, @wait
    assert {:ok, first} = details(c.store)
    assert first.record["execution"]["lease_until"] < config.deadline_at
    wait_past(first.record["execution"]["lease_until"])
    assert {:ok, renewed} = details(c.store)
    assert renewed.record["execution"]["lease_until"] == config.deadline_at
    wait_past(config.deadline_at)

    send(model, :answer)
    assert {:error, %RunError{reason: :deadline_exceeded}} = Task.await(task, @wait)
    assert {:ok, %{status: :uncertain}} = recover(c.store, renewed)
  end

  @tag :postgres
  @tag backend: :inline
  test "renewal requires the same SQL schema as other continuation writes", c do
    assert {:ok, %{record: _}} =
             Store.transition(c.store, :agent, "run", :absent, Fixture.create("run"))

    horizon = System.system_time(:millisecond) + 20_000

    assert {:ok, %{record: claimed}} =
             Store.transition(c.store, :agent, "run", 1, Fixture.claim(horizon))

    # Simulate a legacy claim made before lease projections were seeded on claim.
    assert %{num_rows: 1} =
             TestRepo.query!("DELETE FROM #{c.table} WHERE key LIKE 'continuation_lease:%'")

    [drop_index | _] = Store.Postgres.migration_sql(:down, version: 4, table: c.table)
    TestRepo.query!(drop_index)

    assert {:error, {:store_migration_required, 4}} =
             Store.transition(c.store, :agent, "run", 2, Lease.command(claimed, 20_000))

    assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")
    assert lease_rows(c.table) == 0
  end

  for backend <- [:inline, :segmented] do
    @tag :postgres
    @tag backend: backend
    test "expired and stale leases leave the PostgreSQL connection usable (#{backend})", c do
      assert {:ok, _} = Store.transition(c.store, :agent, "run", :absent, Fixture.create("run"))
      horizon = System.system_time(:millisecond) + @lease

      assert {:ok, %{record: claimed}} =
               Store.transition(c.store, :agent, "run", 1, Fixture.claim(horizon))

      renewal = Lease.command(claimed, @lease)
      stale = update_in(renewal, ["payload", "fence"], &(&1 + 1))
      assert {:error, :stale_owner} = Store.transition(c.store, :agent, "run", 2, stale)
      wait_past(horizon)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :lease_expired} =
                   Store.transition(c.store, :agent, "run", 2, renewal)

          assert {:error, :stale_owner} = Store.transition(c.store, :agent, "run", 2, stale)
          assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")
        end)

      refute log =~ "disconnect"
      assert lease_rows(c.table) == 1
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    if backend != :ets, do: @tag(:postgres)
    @tag backend: backend
    test "an expired fence cannot renew a successor's lease (#{backend})", c do
      assert {:ok, _} = Store.transition(c.store, :agent, "run", :absent, Fixture.create("run"))
      horizon = System.system_time(:millisecond) + @lease

      assert {:ok, %{record: claimed}} =
               Store.transition(c.store, :agent, "run", 1, Fixture.claim(horizon))

      wait_past(horizon)
      assert {:ok, _} = Store.transition(c.store, :agent, "run", 2, Fixture.command("recover"))

      assert {:ok, %{record: successor}} =
               Store.transition(
                 c.store,
                 :agent,
                 "run",
                 3,
                 Fixture.claim(System.system_time(:millisecond) + @lease, "successor")
               )

      assert {:error, :stale_owner} =
               Store.transition(c.store, :agent, "run", 2, Lease.command(claimed, @lease))

      assert {:ok, ^successor} = Store.load_record(c.store, :agent, "run")
    end
  end

  test "renewal changes only the lease, uses the earlier cap and compares the exact epoch and horizon" do
    ready =
      Fixture.ready()
      |> put_in(["execution", "deadline_at"], 2_900)
      |> put_in(["execution", "expires_at"], 2_450)

    assert {:ok, %{record: claimed}} =
             Transition.apply(ready, Fixture.key(), 1, Fixture.claim(2_000), 1_001)

    renewal = Lease.command(claimed, 1_500)

    assert {:ok, %{record: renewed, receipt: nil, replayed: false, lease_remaining_ms: 700}} =
             Transition.apply(claimed, Fixture.key(), 2, renewal, 1_750)

    assert renewed == Lease.put_until(claimed, 2_450)
    assert {:error, :conflict} = Transition.apply(renewed, Fixture.key(), 2, renewal, 1_751)
    assert {:error, :lease_expired} = Transition.apply(claimed, Fixture.key(), 2, renewal, 2_000)

    wrong_fence = put_in(renewal, ["payload", "fence"], claimed["execution"]["fence"] + 1)

    assert {:error, :stale_owner} =
             Transition.apply(claimed, Fixture.key(), 2, wrong_fence, 1_751)

    assert {:error, :invalid_transition} =
             Transition.apply(renewed, Fixture.key(), 2, Fixture.command("recover"), 2_001)

    {:ok, %{record: released}} =
      Transition.apply(claimed, Fixture.key(), 2, Fixture.command("recover"), 2_001)

    {:ok, %{record: successor}} =
      Transition.apply(released, Fixture.key(), 3, Fixture.claim(4_000, "fresh"), 2_002)

    assert successor["execution"]["lease_until"] == 2_450
    assert {:error, :stale_owner} = Transition.apply(successor, Fixture.key(), 4, renewal, 2_003)

    assert {:error, :lease_expired} =
             Transition.apply(renewed, Fixture.key(), 2, Lease.command(renewed, 1_500), 2_450)
  end

  defp start_run(target, config, observer) do
    agent = ExAgent.new(model: %Test{script: [holding_request(observer, "done")]})
    Task.async(fn -> execute(target, config, agent) end)
  end

  defp holding_request(observer, response) do
    fn _, _ ->
      send(observer, {:in_model, self()})

      receive do
        :answer -> response
      after
        @wait -> raise "model release timed out"
      end
    end
  end

  defp execute(:agent, config, agent), do: ExAgent.run(agent, "run", continuation: config)

  defp execute(:agent_stream, config, agent),
    do: ExAgent.run(agent, "run", continuation: config, stream_text: true)

  defp execute(workflow, config, agent) do
    leaf =
      config
      |> Map.take([:definition, :policy, :model_ref, :model_codec])
      |> Map.merge(%{id: "leaf", agent: agent, output_ref: ref("output")})

    opts = [id: "workflow", version: "1", kind: :sequence, steps: [leaf]]

    opts =
      if workflow == Flow do
        Keyword.merge(opts,
          kind: :parallel,
          merge_version: "1",
          merge: fn [branch] ->
            {:ok, branch["output"]}
          end
        )
      else
        opts
      end

    config = Map.drop(config, [:definition, :model_ref, :model_codec])
    workflow.run(workflow.new(opts), "run", continuation: config)
  end

  defp config(store, durability) do
    %{
      id: "run",
      store: store,
      durability: durability,
      definition: ref("agent"),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      },
      expires_at: nil,
      lease_ms: @lease
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp relative_claim(payload, duration),
    do: payload |> Map.delete("lease_until") |> Map.put("lease_ms", duration)

  defp details(store), do: Continuation.get(store, "run", diagnostics: true)
  defp wait_past(at), do: Process.sleep(max(at - System.system_time(:millisecond) + 30, 0))

  defp warm_lease(store, initial, renewal) do
    assert {:ok, _} = Store.transition(store, :agent, "run", :absent, Fixture.create("run"))
    command = update_in(Fixture.claim(), ["payload"], &relative_claim(&1, initial))
    assert {:ok, %{record: claimed}} = Store.transition(store, :agent, "run", 1, command)

    assert {:ok, %{lease_until: until_ms}} =
             Store.transition(store, :agent, "run", 2, Lease.command(claimed, renewal))

    Lease.put_until(claimed, until_ms)
  end

  defp hold_after_query(observer, statement) do
    Process.put(ObservedRepo, fn phase, sql ->
      if phase == :after and sql =~ statement do
        send(observer, {:held_renewal, self()})

        receive do
          :continue_renewal -> :ok
        after
          @wait -> flunk("renewal was never released")
        end
      end
    end)
  end

  defp await_renewal_lock(backend_pid, deadline) do
    query = "SELECT cardinality(pg_blocking_pids($1)) > 0"

    if TestRepo.query!(query, [backend_pid]).rows != [[true]] do
      assert System.monotonic_time(:millisecond) < deadline, "renewal did not wait for the root"
      Process.sleep(5)
      await_renewal_lock(backend_pid, deadline)
    end
  end

  defp journal_rows(nil), do: []

  defp journal_rows(table) do
    TestRepo.query!("""
    SELECT key, md5(data), octet_length(data), updated_at, xmin::text
    FROM #{table} WHERE key NOT LIKE 'continuation_lease:%' ORDER BY key
    """).rows
  end

  defp lease_rows(nil), do: 0

  defp lease_rows(table) do
    [[count]] =
      TestRepo.query!("SELECT count(*) FROM #{table} WHERE key LIKE 'continuation_lease:%'").rows

    count
  end

  defp recover(store, details) do
    Continuation.recover(store, "run",
      record_id: details.record_id,
      revision: details.revision,
      operation_id: "recover",
      actor: :operator,
      authorize: fn _, _, _ -> {:ok, "operator"} end
    )
  end
end
