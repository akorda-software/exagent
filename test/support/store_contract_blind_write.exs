# Explicit falsification. This command must report CAS failures.
# EXAGENT_OFFLINE=1 MIX_ENV=test mix test test/support/store_contract_blind_write.exs
defmodule ExAgent.Store.BlindWriteContractProbe do
  use ExUnit.Case
  use ExAgent.Store.ContractCase

  setup do
    table = :ets.new(:store_contract, [:public])
    {:ok, store: {ExAgent.Test.BlindSnapshotStore, {table, true}}}
  end
end
