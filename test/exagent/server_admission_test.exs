defmodule ExAgent.ServerAdmissionTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Event, PubSub, Server, Store}
  alias ExAgent.Server.Admission

  defmodule LostCommitAck do
    defdelegate capabilities(table), to: Store.ETS
    defdelegate load_record(table, key), to: Store.ETS
    defdelegate transition(table, key, expected, cmd), to: Store.ETS
    defdelegate scan_records(table, ns, q), to: Store.ETS

    def turn_admission(table, scope, key, action) do
      case Store.ETS.turn_admission(table, scope, key, action) do
        {:ok, {:new, _}} -> exit(:lost_reply)
        other -> other
      end
    end
  end

  defp opts(owner) do
    gate = fn ->
      send(owner, {:effect, self()})

      receive do
        :release -> "done"
      end
    end

    [
      agent: ExAgent.new(model: %ExAgent.Models.Test{script: [gate, gate]}),
      namespace: "admission",
      agent_id: ExAgent.RuntimeIdentity.generate_id("chat_"),
      pubsub: :local
    ]
  end

  defp config(durability) do
    ref = %{"id" => "test", "version" => "1"}

    %{
      durability: durability,
      lease_ms: 60_000,
      expires_at: nil,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }
  end

  test "simultaneous keyed chats reserve one run and preserve the terminal event identity" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts})
    key = Server.new_admission_key()
    caller = fn -> Server.chat(server, "once", idempotency_key: key) end
    a = Task.async(caller)
    b = Task.async(caller)
    assert {:ok, %{run_id: run, status: :admitted}} = ack = Task.await(a)
    assert Task.await(b) == ack
    assert_receive {:effect, worker}, 2_000
    assert Server.receipt(server, key) == ack
    assert {:error, :idempotency_conflict} = Server.chat(server, "changed", idempotency_key: key)

    assert {:error, :idempotency_conflict} =
             Server.chat(server, "once", deps: %{a: 1}, idempotency_key: key)

    send(worker, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 2_000
    assert caller.() == ack
    refute_received {:effect, _}
  end

  test "lost ACK can be queried or retried with a different call timeout" do
    server = start_supervised!({Server, opts(self())})
    key = Server.new_admission_key()
    :sys.suspend(server)

    assert {:error, :result_unconfirmed} =
             Server.chat(server, "once", timeout: 1, idempotency_key: key)

    :sys.resume(server)
    assert_receive {:effect, worker}, 2_000
    assert {:ok, _} = ack = Server.receipt(server, key)
    assert Server.chat(server, "once", idempotency_key: key, timeout: 500) == ack
    send(worker, :release)
    refute_received {:effect, _}
  end

  test "the window expires explicitly and reclaimed receipts cannot revive on clock rollback" do
    server = start_supervised!({Server, opts(self()) ++ [max_admission_receipts: 1]})
    expire = Server.new_admission_key(1_500)
    fresh = Server.new_admission_key()
    assert {:ok, _} = Server.send_message(server, "first", idempotency_key: expire)
    assert_receive {:effect, _}, 2_000
    assert {:error, :receipt_limit} = Server.send_message(server, "next", idempotency_key: fresh)
    assert {:error, :not_found} = Server.receipt(server, fresh)
    Process.sleep(max(elem(expire, 0) - System.system_time(:millisecond) + 1, 0))
    assert {:error, :idempotency_expired} = Server.receipt(server, expire)
    assert {:ok, _} = Server.send_message(server, "next", idempotency_key: fresh)

    assert {:error, :idempotency_expired} =
             Server.send_message(server, "first", idempotency_key: expire)

    a = String.duplicate("a", 64)
    b = String.duplicate("b", 64)
    row = %{"fingerprint" => a, "request_id" => "r", "run_id" => "run"}
    claim = {:claim, row, 1}
    {{:ok, {:new, _}}, first} = Admission.apply_action(Admission.blank(), {10, a}, claim, 1)
    {{:ok, {:new, _}}, second} = Admission.apply_action(first, {30, b}, claim, 11)

    assert {{:error, :idempotency_expired}, ^second} =
             Admission.apply_action(second, {10, a}, claim, 1)
  end

  test "commit without an ACK preserves intent before any C7 or model dispatch" do
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: {LostCommitAck, Store.ETS}]
    key = Server.new_admission_key()
    {:ok, first} = Server.start_link(opts)
    assert {:error, :result_unconfirmed} = Server.chat(first, "once", idempotency_key: key)
    GenServer.stop(first)
    {:ok, restored} = Server.start_link(opts)
    assert {:ok, %{status: :admitted}} = ack = Server.receipt(restored, key)
    assert Server.chat(restored, "once", idempotency_key: key) == ack

    assert {:error, :not_found} =
             Store.load_record(Store.scoped(:ets, opts[:namespace]), :agent, opts[:agent_id])

    refute_received {:effect, _}
    GenServer.stop(restored)
  end

  test "a keyed steer uses its reserved run ID once when dequeued" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts ++ [max_pending: 1]})
    {:ok, _} = Server.send_message(server, "hold")
    assert_receive {:effect, first}, 2_000
    key = Server.new_admission_key()
    steer = fn -> Server.steer(server, "next", idempotency_key: key) end
    assert {:ok, %{run_id: run}} = receipt = steer.()
    assert steer.() == receipt

    assert {:error, :queue_full} =
             Server.send_message(server, "third", idempotency_key: Server.new_admission_key())

    send(first, :release)
    assert_receive {:effect, second}, 2_000
    send(second, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 2_000
    assert steer.() == receipt
    refute_received {:effect, _}
  end

  test "a misplaced journal fails closed and differently scoped keys are independent" do
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: :ets]
    {:ok, first} = Server.start_link(opts)
    {:ok, other} = Server.start_link(Keyword.put(opts, :namespace, "other"))
    key = Server.new_admission_key()
    assert {:ok, _} = Server.chat(first, "one", idempotency_key: key)
    assert {:error, :not_found} = Server.receipt(other, key)
    assert {:ok, _} = Server.chat(other, "two", idempotency_key: key)
    {:ok, one_id} = ExAgent.RuntimeIdentity.key(opts[:namespace], :agent, opts[:agent_id])
    {:ok, other_id} = ExAgent.RuntimeIdentity.key("other", :agent, opts[:agent_id])
    [{{:admission, ^one_id}, bytes}] = :ets.lookup(Store.ETS, {:admission, one_id})
    :ets.insert(Store.ETS, {{:admission, other_id}, bytes})
    assert {:error, :invalid_record} = Server.receipt(other, key)

    assert {:error, :invalid_record} =
             Server.chat(other, "three", idempotency_key: Server.new_admission_key())

    GenServer.stop(first)
    GenServer.stop(other)
    :ets.delete(Store.ETS, {:admission, other_id})
  end

  for {mode, store} <- [ephemeral: :ets, durable: {Store.Postgres, ExAgent.TestRepo}] do
    if mode == :durable, do: @tag(:postgres)
    @mode mode
    @store store
    test "#{mode} Store arbitrates competing owners, links C7 and preserves queued intent across restart" do
      opts = opts(self()) ++ [continuation: config(@mode), store: @store]
      {:ok, a} = Server.start_link(opts)
      {:ok, b} = Server.start_link(opts)
      key = Server.new_admission_key()
      a_call = Task.async(fn -> Server.chat(a, "once", idempotency_key: key) end)
      b_call = Task.async(fn -> Server.chat(b, "once", idempotency_key: key) end)
      assert {:ok, %{run_id: run}} = ack = Task.await(a_call)
      assert Task.await(b_call) == ack
      assert_receive {:effect, _}, 2_000
      scoped = Store.scoped(@store, opts[:namespace])

      assert {:ok, %{"execution" => %{"run_id" => ^run}}} =
               Store.load_record(scoped, :agent, opts[:agent_id])

      [active] =
        Enum.filter([a, b], fn pid -> match?({:ok, %{status: :running}}, Server.health(pid)) end)

      queued_key = Server.new_admission_key()

      assert {:ok, _} =
               queued = Server.send_message(active, "queued", idempotency_key: queued_key)

      assert Server.send_message(active, "queued", idempotency_key: queued_key) == queued
      GenServer.stop(a)
      GenServer.stop(b)
      {:ok, restored} = Server.start_link(opts)
      assert Server.receipt(restored, key) == ack
      assert Server.chat(restored, "once", idempotency_key: key) == ack
      assert Server.send_message(restored, "queued", idempotency_key: queued_key) == queued

      assert {:error, :idempotency_conflict} =
               Server.chat(restored, "other", idempotency_key: key)

      refute_received {:effect, _}
      GenServer.stop(restored)
    end
  end

  test "a fresh memory-only Server has its own window and invalid keys fail before IO" do
    opts = opts(self())
    {:ok, first} = Server.start_link(opts)
    key = Server.new_admission_key()
    assert {:ok, _} = Server.chat(first, "once", idempotency_key: key)
    GenServer.stop(first)
    {:ok, second} = Server.start_link(opts)
    assert {:error, :not_found} = Server.receipt(second, key)

    assert_raise ArgumentError, ~r/idempotency_key/, fn ->
      Server.chat(:absent, "once", idempotency_key: "bad")
    end

    GenServer.stop(second)
  end
end
