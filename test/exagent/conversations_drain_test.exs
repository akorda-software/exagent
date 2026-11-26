defmodule ExAgent.ConversationsDrainTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Conversations, Server, Store, TestRepo}
  alias ExAgent.Models.Test

  @manager ExAgent.ConversationsDrainTest.Manager
  @replica ExAgent.ConversationsDrainTest.Replica
  @table ExAgent.ConversationsDrainTest.Store

  setup context do
    adapter =
      case context[:backend] do
        nil ->
          nil

        :ets ->
          start_supervised!({Store.ETS, name: @table})
          {Store.ETS, @table}

        layout ->
          table = "drain_#{System.unique_integer([:positive])}"
          assert :ok = Store.Postgres.migrate(TestRepo, table)

          if layout == :segmented do
            for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
                do: TestRepo.query!(sql)
          end

          on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
          {Store.Postgres, {TestRepo, table: table, segments: layout == :segmented}}
      end

    %{adapter: adapter}
  end

  test "drain finishes the running turn, cancels its queue and rejects further admissions" do
    test = self()

    request = fn _, _ ->
      send(test, {:request, self()})

      receive do
        :finish -> "done"
      end
    end

    model = %Test{script: [request]}

    start_supervised!(
      {Conversations,
       name: @manager,
       idle_timeout: :infinity,
       server: fn _ -> [agent: ExAgent.new(model: model)] end}
    )

    key = {"tenant", "conversation"}
    assert {:ok, owner} = Conversations.ensure(@manager, key)

    run = Task.async(fn -> Server.chat(owner, "running") end)
    assert_receive {:request, model_worker}, 5_000
    assert {:ok, _} = Server.send_message(owner, "queued")

    assert {:error, :result_unconfirmed} = Conversations.drain(@manager, timeout: 100)

    assert {:error, :unavailable} =
             Conversations.call(@manager, key, fn _ ->
               flunk("turn reached the draining owner")
             end)

    assert {:error, :unavailable} = Conversations.ensure(@manager, key)
    assert {:error, :unavailable} = Conversations.ensure(@manager, {"tenant", "cold"})
    assert {:error, :unavailable} = Server.send_message(owner, "late")

    send(model_worker, :finish)
    assert {:ok, %{output: "done"}} = Task.await(run)
    assert :ok = Conversations.drain(@manager)
    refute Process.alive?(owner)
    refute_received {:request, _}
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} preserves confirmed turns and queued cancellation receipts", %{
      adapter: adapter
    } do
      test = self()

      model = %Test{
        script: [
          fn _, _ ->
            send(test, {:request, self()})

            receive do
              :finish -> String.duplicate("done", 600)
            end
          end,
          "adopted"
        ]
      }

      spec = [
        agent: ExAgent.new(model: model),
        store: adapter,
        continuation: config(adapter)
      ]

      start_supervised!({Conversations, name: @manager, server: fn _ -> spec end})
      start_supervised!({Conversations, name: @replica, server: fn _ -> spec end})
      key = {namespace, id} = {"tenant", "conversation"}
      store = Store.scoped(adapter, namespace)
      assert {:ok, owner} = Conversations.ensure(@manager, key)
      run = Task.async(fn -> Server.chat(owner, "running") end)
      assert_receive {:request, model_worker}, 5_000
      assert {:ok, %{status: :executing, lease_until: until_ms}} = Continuation.get(store, id)
      assert is_integer(until_ms)
      admission_key = Server.new_admission_key()

      assert {:ok, %{run_id: queued_run}} =
               Server.send_message(owner, "queued", idempotency_key: admission_key)

      assert {:error, :result_unconfirmed} = Conversations.drain(@manager, timeout: 100)
      send(model_worker, :finish)
      assert {:ok, %{status: :succeeded}} = Task.await(run)
      assert :ok = Conversations.drain(@manager)
      assert {:ok, %{status: :completed, lease_until: nil}} = Continuation.get(store, id)
      assert {:ok, reopened} = Conversations.ensure(@replica, key, create: false)
      assert reopened != owner

      assert {:ok, %{status: :cancelled_before_start, run_id: ^queued_run}} =
               Server.receipt(reopened, admission_key)

      assert {:ok, %{output: "adopted"}} = Server.chat(reopened, "new turn")
    end
  end

  test "a factory finishing after the drain cannot start an owner" do
    test = self()

    factory = fn _ ->
      send(test, {:preparing, self()})

      receive do
        :continue -> [agent: ExAgent.new(model: %Test{})]
      end
    end

    start_supervised!(
      {Conversations, name: @manager, idle_timeout: :infinity, partitions: 1, server: factory}
    )

    key = {"tenant", "late"}
    activation = Task.async(fn -> Conversations.ensure(@manager, key) end)
    assert_receive {:preparing, worker}, 5_000
    assert :ok = Conversations.drain(@manager)
    send(worker, :continue)
    assert {:error, :unavailable} = Task.await(activation)
    assert Conversations.whereis(@manager, key) == nil
  end

  @tag backend: :ets
  test "a crashed active attempt leaves its C7 claim for recovery", %{adapter: adapter} do
    test = self()

    block = fn _, _ ->
      send(test, :dispatched)

      receive do
        :finish -> "done"
      end
    end

    opts = [
      agent: ExAgent.new(model: %Test{script: [block]}),
      store: adapter,
      continuation: config(adapter)
    ]

    start_supervised!({Conversations, name: @manager, server: fn _ -> opts end})
    key = {namespace, id} = {"tenant", "crash"}
    store = Store.scoped(adapter, namespace)
    assert {:ok, owner} = Conversations.ensure(@manager, key)
    caller = Task.async(fn -> Server.chat(owner, "input") end)
    assert_receive :dispatched, 5_000
    assert {:ok, %{status: :executing, lease_until: horizon}} = Continuation.get(store, id)
    worker = :sys.get_state(owner).current.pid

    assert {:error, :result_unconfirmed} = Conversations.drain(@manager, timeout: 100)
    Process.exit(worker, :kill)
    assert {:error, %ExAgent.RunError{reason: {:crashed, :killed}}} = Task.await(caller)
    assert {:error, :result_unconfirmed} = Conversations.drain(@manager)
    refute Process.alive?(owner)

    assert {:ok, %{status: :executing, lease_until: ^horizon}} = Continuation.get(store, id)
  end

  defp config(adapter) do
    %{
      durability: Store.capabilities(adapter).durability,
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
end
