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

  alias ExAgent.Continuation.{Lease, Transition, Writer}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @lease 1_200
  @wait 8_000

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

    if backend == :ets do
      start_supervised!({Store.ETS, name: __MODULE__})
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

      store =
        Store.scoped(
          {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}},
          "lease"
        )

      %{store: store, config: config(store, :durable), table: table}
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
    assert_receive {:writer, writer}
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
    assert_receive {:writer, writer}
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
    assert_receive {:writer, writer}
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

          assert {:error, :lease_expired} = Store.transition(c.store, :agent, "run", 2, stale)
          assert {:ok, ^claimed} = Store.load_record(c.store, :agent, "run")
        end)

      refute log =~ "disconnect"
      assert lease_rows(c.table) == 0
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

    assert {:ok, %{record: renewed, receipt: nil, replayed: false}} =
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
  defp details(store), do: Continuation.get(store, "run", diagnostics: true)
  defp wait_past(at), do: Process.sleep(max(at - System.system_time(:millisecond) + 30, 0))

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
