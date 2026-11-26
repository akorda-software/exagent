defmodule ExAgent.Store.Postgres.Leases do
  @moduledoc false

  # A lease is created on the first heartbeat. It has the same transaction
  # and root lock as journal transitions. No fragment, receipt or journal
  # timestamp changes when the clock horizon advances.
  @prefix "continuation_lease:"

  def projection(table, root) do
    "(SELECT lease.data FROM #{table} AS lease WHERE lease.key = '#{@prefix}' || #{root}.key)"
  end

  def lock_root(repo, table, physical, timeout) do
    # A SQL lock timeout rolls back on the same connection, even close to expiry.
    with {:ok, _} <- query(repo, "SELECT set_config('lock_timeout', $1, true)", ["#{timeout}ms"]) do
      case query(repo, "SELECT key FROM #{table} WHERE key = $1 FOR UPDATE", [physical]) do
        {:ok, %{rows: [[^physical]]}} -> :ok
        {:ok, %{rows: []}} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end
  end

  def read(repo, table, physical) do
    case query(repo, "SELECT data FROM #{table} WHERE key = $1", [key(physical)]) do
      {:ok, %{rows: [[data]]}} -> {:ok, data}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  def write(repo, table, physical, projection) do
    sql = """
    INSERT INTO #{table} (key, data) VALUES ($1, $2)
    ON CONFLICT (key) DO UPDATE SET data = EXCLUDED.data
    """

    with {:ok, _} <- query(repo, sql, [key(physical), Jason.encode!(projection)]), do: :ok
  end

  def clear(repo, table, physical) do
    with {:ok, _} <- query(repo, "DELETE FROM #{table} WHERE key = $1", [key(physical)]),
         do: :ok
  end

  defp key(physical), do: @prefix <> physical

  defp query(repo, sql, params), do: repo.query(sql, params, log: false, telemetry_event: nil)
end
