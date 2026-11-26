defmodule ExAgent.Test.BlindSnapshotStore do
  @moduledoc false
  @behaviour ExAgent.Store

  @impl true
  def capabilities({_table, claims_cas?}),
    do: %{snapshot_cas: claims_cas?, continuation: :none, durability: :ephemeral}

  @impl true
  def save_agent_snapshot({table, _}, snapshot) do
    true = :ets.insert(table, {snapshot.agent_id, snapshot})
    :ok
  end

  @impl true
  def load_agent_snapshot({table, _}, id) do
    case :ets.lookup(table, id) do
      [{^id, snapshot}] -> {:ok, snapshot}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  def list_agent_snapshots({table, _}),
    do: {:ok, Enum.map(:ets.tab2list(table), fn {_id, snapshot} -> snapshot end)}

  @impl true
  def delete_agent_snapshot({table, _}, id) do
    true = :ets.delete(table, id)
    :ok
  end
end
