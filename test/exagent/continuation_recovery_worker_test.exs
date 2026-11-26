defmodule ExAgent.ContinuationRecoveryWorkerTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{Lease, Recovery}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @table ExAgent.RecoveryWorkerTest.Store

  defmodule ClockRepo do
    def query(sql, params, opts \\ []) do
      milliseconds = Agent.get(__MODULE__, & &1)
      sql = String.replace(sql, "clock_timestamp()", "to_timestamp(#{milliseconds}/1000.0)")
      TestRepo.query(sql, params, opts)
    end

    defdelegate transaction(fun, opts), to: TestRepo
    defdelegate rollback(reason), to: TestRepo
  end

  setup context do
    clock = start_supervised!({Agent, fn -> 1_000 end}, id: :clock)

    adapter =
      case context[:backend] do
        nil ->
          start_supervised!({Store.ETS, name: @table})

          :sys.replace_state(@table, fn {table, headers, _} ->
            {table, headers, fn -> Agent.get(clock, & &1) end}
          end)

          {Store.ETS, @table}

        layout ->
          # PostgreSQL's documented Store clock expression is replaced only in
          # this Repo adapter. Transactions, data and lease rows stay real.
          true = Process.register(clock, ClockRepo)

          table = "recovery_#{System.unique_integer([:positive])}"
          assert :ok = Store.Postgres.migrate(TestRepo, table)

          if layout == :segmented do
            for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
                do: TestRepo.query!(sql)
          end

          on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
          {Store.Postgres, {ClockRepo, table: table, segments: layout == :segmented}}
      end

    %{store: Store.scoped(adapter, "tenant-a"), clock: clock, adapter: adapter}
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

  test "concurrent sweepers confirm one recover transition", %{store: store, clock: clock} do
    claim(store, "race")
    time(clock, 2_000)
    test = self()

    auth = fn :system, :recover, target ->
      send(test, {:authorize, self(), target.operation_id})

      receive do
        :proceed -> {:ok, "system"}
      end
    end

    first = worker(store, [authorize: auth], :first)
    second = worker(store, [authorize: auth], :second)
    one = Task.async(fn -> Recovery.sweep(first) end)
    two = Task.async(fn -> Recovery.sweep(second) end)
    assert_receive {:authorize, _, operation_id}, 5_000
    assert_receive {:authorize, _, ^operation_id}, 5_000
    send(first, :proceed)
    send(second, :proceed)

    counts = Enum.sort_by(Task.await_many([one, two]), fn {:ok, count} -> count.applied end)
    assert [{:ok, %{applied: 0, replayed: 1}}, {:ok, %{applied: 1, replayed: 0}}] = counts
    assert {:ok, %{status: :ready, revision: 3}} = Continuation.get(store, "race")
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
        decide: fn run ->
          assert [effect] = run.effects
          config = config(store, run.id)
          opts = [agent: agent, continuation: config]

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
               %{response: response, model_data: %{"index" => 1}}, opts}

            "retry" ->
              {:retry_effect, effect.effect_id,
               opts ++ [accept_duplicate_risk: true, idempotency_key: "model-key"]}

            "leave" ->
              {:retry_effect, effect.effect_id, opts ++ [idempotency_key: "model-key"]}
          end
        end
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
        decide: fn run ->
          effect = Enum.find(run.effects, &(&1.kind == :tool))

          case {run.id, :atomics.get(lookup?, 1)} do
            {"read", _} -> {:retry_effect, effect.effect_id, []}
            {"write", 1} -> {:reconcile_tool, effect.effect_id, write}
            {"manual", 1} -> :leave
            {_, 0} -> {:retry_effect, effect.effect_id, accept_duplicate_risk: true}
          end
        end
      )

    assert {:ok, %{applied: 3}} = Recovery.sweep(worker)
    assert {:ok, %{applied: 1, rejected: 2}} = Recovery.sweep(worker)
    assert {:ok, %{status: :ready, continuation: reference}} = Continuation.get(store, "read")
    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "write")
    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "manual")
    refute_received {:lookup, _}
    refute_received {:dispatch, _, _, _}

    :atomics.put(lookup?, 1, 1)
    assert {:ok, %{applied: 1, left: 1}} = Recovery.sweep(worker)
    assert_received {:lookup, ^write_key}
    assert {:ok, %{status: :ready}} = Continuation.get(store, "write")
    refute_received {:dispatch, _, _, _}

    {_, agent} = fixtures["read"]

    assert {:ok, %{output: "done"}} =
             ExAgent.resume(agent, reference, continuation: config(store, "read"))

    assert_received {:dispatch, "read", 2, ^read_key}
    refute_received {:dispatch, _, _, _}
  end

  defp confirm_write(test, key) do
    send(test, {:lookup, key})
    {:confirmed, %{"status" => "succeeded", "data" => "from the service"}}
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
      policy: %{"id" => "test", "version" => "1"},
      decide: fn _ -> :leave end,
      interval_ms: 60_000
    ]

    start_supervised!({Recovery, Keyword.merge(defaults, overrides)}, id: id)
  end

  defp time(clock, ms), do: Agent.update(clock, fn _ -> ms end)

  defp claim(store, id) do
    create =
      put_in(Fixture.create(id), ~w(payload snapshot metadata), %{
        "fixture" => String.duplicate("x", 2_500)
      })

    assert {:ok, _} = Store.transition(store, :agent, id, :absent, create)
    assert {:ok, %{record: record}} = Store.transition(store, :agent, id, 1, Fixture.claim())
    record
  end
end
