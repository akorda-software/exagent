defmodule ExAgent.PublishedContinuationRestoreTest do
  # Stored record bytes written by the published 2.3.0 runtime (agent Frame 3 tree
  # with a scope-1 child frame, composition Frame 10, flow Frame 11 and abort
  # frame 2) must keep restoring after prototype formats were removed.
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.{Continuation, Server, Store}
  alias ExAgent.PublishedContinuationFixture, as: Fixture

  @fixtures Path.expand("../fixtures/published-2.3.0", __DIR__)

  setup do
    start_supervised!({Store.ETS, table: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, Fixture.namespace())
    for id <- Fixture.ids(), do: import!(id)
    %{store: store}
  end

  test "a delegated Frame 3 tree approves and resumes without replaying confirmed work", c do
    {root, config} = Fixture.tree(self(), c.store)
    reference = approve(c.store, "tree", 3)

    assert {:ok, %{status: :succeeded, output: "root done"}} =
             ExAgent.resume(root, reference, continuation: config)

    assert_receive {:effect, "child-effect"}
    refute_receive {:effect, "sibling"}
  end

  test "a paused Frame 10 sequence approves and resumes at its paused step", c do
    {definition, opts} = Fixture.sequence(self(), c.store)
    reference = approve(c.store, "sequence", 10)

    assert {:ok, %{status: :completed, output: "B output"}} =
             Composition.resume(definition, reference, opts)

    assert_receive {:effect, "b-effect"}
  end

  test "a paused Frame 11 flow approves and resumes its paused branch", c do
    {definition, opts} = Fixture.flow(self(), c.store)
    reference = approve(c.store, "flow", 11)
    assert {:ok, %{status: :completed, output: output}} = Flow.resume(definition, reference, opts)
    assert Enum.map(output, &{&1["id"], &1["output"]}) == [{"A", "A done"}, {"B", "B done"}]
    assert_receive {:effect, "b-effect"}
  end

  test "an abort frame 2 record restores the Server model and stays cancelled", c do
    {:ok, record} = Store.load_record(c.store, :agent, "abort")
    assert record["execution"]["progress"]["runtime"]["abort_frame_version"] == 2
    opts = Fixture.server_options(self(), {Store.ETS, __MODULE__}, "abort")
    server = start_supervised!({Server, opts})
    assert {:ok, %{status: :cancelled, record: ^record}} = Server.continuation(server)
    assert {:ok, %{output: "done"}} = Server.chat(server, "after abort")
  end

  defp import!(id) do
    key = {Fixture.namespace(), :agent, id}
    {:ok, physical} = Continuation.Record.key(key)
    bytes = File.read!(Path.join(@fixtures, id <> ".json"))
    {:ok, _} = Continuation.Record.decode(bytes, key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  defp approve(store, id, frame_version) do
    {:ok, record} = Store.load_record(store, :agent, id)
    assert record["execution"]["progress"]["runtime"]["frame_version"] == frame_version
    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      Continuation.decide(store, id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve-#{id}",
        actor: "human",
        authorize: fn actor, _, _ -> {:ok, actor} end,
        approval_id: approval_id,
        payload_hash: approval["payload_hash"]
      )

    %{
      version: 1,
      id: id,
      record_id: approved["record_id"],
      revision: approved["revision"],
      run_id: approved["execution"]["run_id"]
    }
  end
end
