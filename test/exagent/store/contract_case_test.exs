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
