defmodule ExAgent.Store.ETSContractTest do
  use ExUnit.Case, async: true
  use ExAgent.Store.ContractCase

  alias ExAgent.Store

  setup do
    name = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: name})
    store = {Store.ETS, name}
    assert %{snapshot_cas: true} = Store.capabilities(store)
    assert {:ok, %{items: [], cursor: nil}} = Store.list_agent_headers(store)
    {:ok, store: store}
  end
end

defmodule ExAgent.Store.PostgresContractTest do
  use ExUnit.Case
  @moduletag :postgres
  use ExAgent.Store.ContractCase

  alias ExAgent.{Store, TestRepo}
  alias ExAgent.Store.Postgres

  setup do
    table = "store_contract_#{System.unique_integer([:positive])}"
    store = {Postgres, {TestRepo, table: table}}

    on_exit(fn ->
      for version <- [2, 1],
          sql <- Postgres.migration_sql(:down, version: version, table: table) do
        TestRepo.query!(sql)
      end
    end)

    for version <- [1, 2], sql <- Postgres.migration_sql(:up, version: version, table: table) do
      TestRepo.query!(sql)
    end

    assert %{snapshot_cas: true} = Store.capabilities(store)
    assert {:ok, %{items: [], cursor: nil}} = Store.list_agent_headers(store)
    {:ok, store: store}
  end
end

defmodule ExAgent.Store.SnapshotOnlyContractTest do
  use ExUnit.Case, async: true
  use ExAgent.Store.ContractCase

  setup do
    table = :ets.new(:store_contract, [:public])
    {:ok, store: {ExAgent.Test.BlindSnapshotStore, {table, false}}}
  end
end

defmodule ExAgent.Store.ContractDeclarationTest do
  use ExUnit.Case, async: true

  alias ExAgent.Store

  defmodule BrokenAtomicStore do
    def capabilities(_), do: %{snapshot_cas: true, continuation: :atomic, durability: :durable}
  end

  test "rejects an atomic declaration without its callbacks" do
    assert_raise ArgumentError,
                 ~r/continuation: :atomic.*load_record\/2.*transition\/4.*scan_records\/3/,
                 fn ->
                   Store.ContractCase.check_declaration!({BrokenAtomicStore, nil})
                 end
  end

  test "the namespace helper operates on the physical IDs supplied to a custom adapter" do
    table = :ets.new(:header_keys, [:public])
    adapter = {ExAgent.Test.BlindSnapshotStore, {table, false}}
    namespace = "tenant_%/α"
    scoped = Store.scoped(adapter, namespace)

    snapshot = ExAgent.Server.Snapshot.new(agent_id: "shared/雪")
    assert :ok = Store.save_agent_snapshot(adapter, snapshot)
    assert :ok = Store.save_agent_snapshot(scoped, snapshot)
    assert {:ok, rows} = ExAgent.Test.BlindSnapshotStore.list_agent_snapshots(elem(adapter, 1))
    assert Enum.count(rows, &Store.agent_key_in_namespace?(&1.agent_id, nil)) == 1
    assert Enum.count(rows, &Store.agent_key_in_namespace?(&1.agent_id, namespace)) == 1
    refute Enum.any?(rows, &Store.agent_key_in_namespace?(&1.agent_id, "tenant_%/β"))
    assert Store.agent_key_in_namespace?(snapshot.agent_id, nil)
    refute Store.agent_key_in_namespace?(snapshot.agent_id, namespace)
  end
end
