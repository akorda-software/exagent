defmodule ExAgent.Frame10CASTest do
  use ExUnit.Case, async: false
  alias ExAgent.Store
  alias ExAgent.Frame10OperationsFixture, as: F
  alias ExAgent.Continuation.{Frame, Lease, Outcome, Record, ScopeLedger}

  defmodule FaultStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record(c, key), do: Store.ETS.load_record(c.table, key)
    def scan_records(c, namespace, query), do: Store.ETS.scan_records(c.table, namespace, query)

    def transition(c, key, expected, command) do
      case Agent.get_and_update(c.fault, &{&1, :ok}) do
        :before ->
          {:error, :save_failed}

        :after ->
          {:ok, _} = Store.ETS.transition(c.table, key, expected, command)
          {:error, :lost_ack}

        :ok ->
          Store.ETS.transition(c.table, key, expected, command)
      end
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    fault = start_supervised!({Agent, fn -> :ok end})
    store = Store.scoped({FaultStore, %{table: __MODULE__, fault: fault}}, "cas10")
    %{store: store, fault: fault}
  end

  test "two simultaneous claimants, operation conflict, and old receipt is not new authority", %{
    store: store
  } do
    r = F.commit(store, nil, F.create())

    tasks =
      for attempt <- ~w(left right) do
        Task.async(fn ->
          receive do
            :go ->
              Store.transition(store, :agent, "conversation", r["revision"], F.claim(attempt))
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    results = Enum.map(tasks, &Task.await(&1, 30_000))
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :conflict})) == 1
    {:ok, current} = Store.load_record(store, :agent, "conversation")
    assert {:ok, bytes} = Record.encode(current, {store.namespace, :agent, "conversation"})
    assert {:ok, ^current} = Record.decode(bytes, {store.namespace, :agent, "conversation"})

    {id, _} =
      Enum.find(current["receipts"], fn {_, receipt} -> receipt["operation"] == "claim" end)

    conflict = F.claim("different") |> Map.put("operation_id", id)

    assert {:error, :operation_conflict} =
             Store.transition(store, :agent, "conversation", r["revision"], conflict)

    forged = F.worker(current, "frontier_open") |> put_in(["payload", "attempt_id"], "not-owner")

    assert {:error, _} =
             Store.transition(store, :agent, "conversation", current["revision"], forged)

    assert {:ok, ^current} = Store.load_record(store, :agent, "conversation")
  end

  test "attach has no partial child/scope/authority/source on save failure or stale CAS", c do
    {r, payload} = F.attached(c.store, F.started(c.store))
    cmd = F.worker(r, "node_attach", payload)
    failed_write(c, r, cmd)

    assert {:error, :conflict} =
             Store.transition(c.store, :agent, "conversation", r["revision"] - 1, cmd)

    for field <- ~w(owner_id attempt_id fence epoch) do
      bad =
        update_in(cmd, ["payload", field], fn value ->
          if is_integer(value), do: value + 1, else: value <> "-stale"
        end)

      assert {:error, _} = Store.transition(c.store, :agent, "conversation", r["revision"], bad)
      assert {:ok, ^r} = Store.load_record(c.store, :agent, "conversation")
    end

    r = F.commit(c.store, r, cmd)
    assert F.root(r)["scope"]["nodes"]["D"]["parent_run_id"] == "B"
  end

  test "checking the workflow frame validates the shared ledger once for both nodes", c do
    {record, payload} = F.attached(c.store, F.started(c.store))
    root = c.store |> F.op(record, "node_attach", payload) |> F.root()
    assert map_size(root["children"]) == 2

    parent = self()

    worker =
      Task.async(fn ->
        receive do
          :validate -> send(parent, {:validated, Frame.validate(root)})
        end

        receive do
          :stop -> :ok
        end
      end)

    pid = worker.pid
    session = :trace.session_create(:workflow_ledger_validation, self(), [])
    mfa = {ScopeLedger, :validate, 1}

    try do
      assert 1 = :trace.function(session, mfa, true, [:local])
      assert 1 = :trace.process(session, pid, true, [:call, :arity])
      send(pid, :validate)
      assert_receive {:validated, :ok}, 5_000
      delivered = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}, 5_000
      assert_received {:trace, ^pid, :call, ^mfa}
      refute_received {:trace, ^pid, :call, ^mfa}
    after
      :trace.session_destroy(session)
      send(pid, :stop)
      Task.await(worker)
    end

    corrupt = put_in(root, ["scope", "nodes", "D", "requests"], 1)
    assert {:error, :invalid_continuation_frame} = Frame.validate(corrupt)
  end

  test "an overlay cannot spend a byte reserved for workflow cleanup", c do
    record = c.store |> F.started() |> Lease.put_until(9_998)
    key = {c.store.namespace, :agent, "conversation"}
    limit_path = ~w(execution progress runtime authority root checkpoint_limit)
    blank = put_in(record, limit_path, 1)
    bytes = byte_size(Jason.encode!(blank)) + Record.cleanup_reserve_bytes(blank)
    limit = bytes + byte_size(Integer.to_string(bytes)) - 1
    record = put_in(record, limit_path, limit)
    assert {:ok, checked} = Record.check(record, key)
    assert checked.remaining_bytes == 0

    lease = Lease.project(record)
    same_width = Jason.encode!(%{lease | "lease_until" => 9_999})
    wider = Jason.encode!(%{lease | "lease_until" => 10_000})

    assert {:ok, accepted} = Record.overlay_lease(checked, same_width)
    assert accepted.record === Lease.put_until(record, 9_999)
    assert {:error, :record_limit} = Record.overlay_lease(checked, wider)
    assert {:error, :record_limit} = record |> Lease.put_until(10_000) |> Record.validate(key)
  end

  test "raw and final have atomic source/outcome/observation projections; lost ACK replays once",
       c do
    r = F.model(c.store, F.started(c.store), "B", "request", [F.call("plain", "call")])
    target = F.target("B", "request", "call")
    r = F.prepare(c.store, r, target, %{})
    r = F.op(c.store, r, "begin_effect", target)

    bytes =
      Outcome.encode(%ExAgent.Message.Part.ToolReturn{
        tool_name: "plain",
        tool_call_id: "call",
        content: "X",
        status: :succeeded
      })

    payload =
      Map.merge(target, %{"result" => bytes, "control" => %{"retry" => false, "error" => nil}})

    raw = F.worker(r, "outcome", payload)
    failed_write(c, r, raw)
    Agent.update(c.fault, fn _ -> :after end)

    assert {:error, :lost_ack} =
             Store.transition(c.store, :agent, "conversation", r["revision"], raw)

    assert {:ok, %{record: next, replayed: true}} =
             Store.transition(c.store, :agent, "conversation", r["revision"], raw)

    assert next["revision"] == r["revision"] + 1
    r = F.op(c.store, next, "call_wrap", target)
    settle = F.worker(r, "call_settle", payload)
    failed_write(c, r, settle)
    r = F.commit(c.store, r, settle)

    assert {:ok, %{record: ^r, replayed: true}} =
             Store.transition(c.store, :agent, "conversation", next["revision"] - 1, raw)

    assert {:error, _} =
             Store.transition(
               c.store,
               :agent,
               "conversation",
               r["revision"],
               F.worker(r, "begin_effect", target)
             )
  end

  test "pause failure cannot publish approvals or refund; stale epoch cannot suspend", c do
    r = F.awaiting_pause(c.store)
    cmd = F.worker(r, "pause", %{"elapsed_ms" => 5})
    failed_write(c, r, cmd)
    stale = put_in(cmd, ["payload", "epoch"], 0)
    assert {:error, _} = Store.transition(c.store, :agent, "conversation", r["revision"], stale)
    assert {:ok, ^r} = Store.load_record(c.store, :agent, "conversation")
    paused = F.commit(c.store, r, cmd)
    assert paused["execution"]["progress"]["active_budget"]["reserved_ms"] == nil
    assert paused["execution"]["progress"]["active_budget"]["remaining_ms"] <= 59_995
    assert map_size(paused["execution"]["progress"]["approvals"]) == 2
  end

  defp failed_write(c, r, command) do
    Agent.update(c.fault, fn _ -> :before end)

    assert {:error, :save_failed} =
             Store.transition(c.store, :agent, "conversation", r["revision"], command)

    assert {:ok, ^r} = Store.load_record(c.store, :agent, "conversation")
  end
end
