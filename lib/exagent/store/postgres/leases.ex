defmodule ExAgent.Store.Postgres.Leases do
  @moduledoc false

  # A lease is created with the claim. It has the same transaction and root
  # lock as journal transitions. No fragment, receipt or journal timestamp
  # changes when the clock horizon advances.
  @prefix "continuation_lease:"

  def projection(table, root) do
    "(SELECT lease.data FROM #{table} AS lease WHERE lease.key = '#{@prefix}' || #{root}.key)"
  end

  def lock_root(repo, table, physical) do
    case query(repo, "SELECT key FROM #{table} WHERE key = $1 FOR UPDATE", [physical]) do
      {:ok, %{rows: [[^physical]]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def read(repo, table, physical) do
    case query(repo, "SELECT data FROM #{table} WHERE key = $1", [key(physical)]) do
      {:ok, %{rows: [[data]]}} -> {:ok, data}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  def write(repo, table, physical, projection),
    do: put(repo, table, physical, projection, "DO UPDATE SET data = EXCLUDED.data")

  def seed(repo, table, physical, record) do
    case ExAgent.Continuation.Lease.project(record) do
      nil -> :ok
      projection -> put(repo, table, physical, projection, "DO NOTHING")
    end
  end

  defp put(repo, table, physical, projection, on_conflict) do
    sql = """
    INSERT INTO #{table} (key, data) VALUES ($1, $2)
    ON CONFLICT (key) #{on_conflict}
    """

    with {:ok, _} <- query(repo, sql, [key(physical), Jason.encode!(projection)]), do: :ok
  end

  def clear(repo, table, physical) do
    with {:ok, _} <- query(repo, "DELETE FROM #{table} WHERE key = $1", [key(physical)]),
         do: :ok
  end

  def key(physical), do: @prefix <> physical

  defp query(repo, sql, params), do: repo.query(sql, params, log: false, telemetry_event: nil)
end
