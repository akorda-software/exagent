defmodule ExAgent.Store.Postgres.Retention do
  @moduledoc false
  alias ExAgent.Retention.Subject
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Leases

  def admit(db, "agent:" <> id, operation) do
    if RuntimeIdentity.reserved?(id) do
      key = key(id)

      with {:ok, phase} <- locked_phase(db, key), do: Subject.allow(phase, operation)
    else
      :ok
    end
  end

  def admit(_, _, _), do: :ok

  def status(db, id), do: phase(db, key(id), "")

  def fence({_, table, _} = db, id) do
    key = key(id)

    sql = """
    INSERT INTO #{table} AS marker (key, data) VALUES ($1, 'closing')
    ON CONFLICT (key) DO UPDATE SET data = 'closing' WHERE marker.data = 'open'
    RETURNING data
    """

    case query(db, sql, [key]) do
      {:ok, %{rows: [["closing"]]}} -> {:ok, :closing}
      {:ok, %{rows: []}} -> phase(db, key, "")
      {:error, _} = error -> error
    end
  end

  # This row lock shares the subject boundary with every guarded writer.
  # A writer with a stale SQL snapshot must see the marker or fail serialization.
  def lock_fence(db, id) do
    case phase(db, key(id), " FOR UPDATE") do
      {:ok, phase} when phase in [:closing, :sealed] -> :ok
      {:ok, :open} -> {:error, :missing_fence}
      {:error, _} = error -> error
    end
  end

  def finish({_, table, _} = db, id, outcome, phase) do
    physical = "agent:" <> id

    with :ok <- erase_rows(db, physical, id, outcome),
         {:ok, _} <-
           query(db, "UPDATE #{table} SET data = $2 WHERE key = $1", [key(id), to_string(phase)]) do
      {:ok, %{phase: phase, outcome: outcome}}
    end
  end

  defp erase_rows({_, table, _} = db, physical, id, :deleted) do
    # The foreign keys cascade through the segment and receipt rows.
    with {:ok, _} <-
           query(db, "DELETE FROM #{table} WHERE key IN ($1, $2, $3)", [
             physical,
             "admission:" <> id,
             Leases.key(physical)
           ]),
         do: :ok
  end

  defp erase_rows(_, _, _, {:retained, _}), do: :ok

  defp locked_phase({_, table, _} = db, key) do
    case phase(db, key, " FOR SHARE", :absent) do
      {:ok, :absent} ->
        sql =
          "INSERT INTO #{table} (key, data) VALUES ($1, 'open') ON CONFLICT (key) DO NOTHING"

        with {:ok, _} <- query(db, sql, [key]),
             do: phase(db, key, " FOR SHARE", :absent)

      reply ->
        reply
    end
  end

  defp phase({_, table, _} = db, key, lock, missing \\ :open) do
    case query(db, "SELECT data FROM #{table} WHERE key = $1#{lock}", [key]) do
      {:ok, %{rows: []}} -> {:ok, missing}
      {:ok, %{rows: [["open"]]}} -> {:ok, :open}
      {:ok, %{rows: [["closing"]]}} -> {:ok, :closing}
      {:ok, %{rows: [["sealed"]]}} -> {:ok, :sealed}
      {:ok, _} -> {:error, :invalid_retention_marker}
      {:error, _} = error -> error
    end
  end

  defp key(id), do: "retention_subject:" <> Subject.key(id)

  defp query({repo, _, _}, sql, params),
    do: repo.query(sql, params, log: false, telemetry_event: nil)
end
