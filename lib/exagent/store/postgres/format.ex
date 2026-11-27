defmodule ExAgent.Store.Postgres.Format do
  @moduledoc false
  alias ExAgent.Store.Format

  @key "format:level"
  @audit_prefix "format:audit:"

  def projection(table), do: "(SELECT data FROM #{table} WHERE key = '#{@key}')"

  def level(repo, table) do
    case query(repo, "SELECT " <> projection(table), []) do
      {:ok, %{rows: [[bytes]]}} -> write_level(bytes)
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  def write_level(nil), do: {:ok, Format.initial()}

  def write_level(bytes) do
    with {:ok, level} <- parse(bytes),
         :ok <- Format.readable(:store, level, Format.latest()),
         do: {:ok, level}
  end

  def initialize(repo, table, level),
    do: query(repo, "INSERT INTO #{table} (key, data) VALUES ($1, $2)", [@key, to_string(level)])

  # The schema migration holds the relation lock when unenrolling the Store.
  def remove(repo, table, initial_level) do
    case read(repo, table, "") do
      {:ok, ^initial_level} -> query(repo, "DELETE FROM #{table} WHERE key = $1", [@key])
      {:ok, _} -> {:error, :store_format_finalized}
      {:error, _} = error -> error
    end
  end

  def finalize(repo, table, change) do
    with {:ok, level} when not is_nil(level) <- read(repo, table, " FOR UPDATE"),
         {:ok, %{rows: [[now]]}} <-
           query(repo, "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint", []),
         {:ok, receipt} <- Format.finalized(change, level, now),
         {:ok, %{num_rows: 1}} <-
           query(
             repo,
             "UPDATE #{table} SET data = $2, updated_at = clock_timestamp() WHERE key = $1",
             [@key, to_string(change.to)]
           ),
         {:ok, %{num_rows: 1}} <-
           query(
             repo,
             "INSERT INTO #{table} (key, data) VALUES ($1, $2)",
             [@audit_prefix <> to_string(change.to), Jason.encode!(receipt)]
           ) do
      {:ok, receipt}
    else
      {:ok, nil} -> {:error, :format_level_uninitialized}
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  defp read(repo, table, lock) do
    case query(repo, "SELECT data FROM #{table} WHERE key = $1" <> lock, [@key]) do
      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:ok, %{rows: [[bytes]]}} ->
        parse(bytes)

      {:error, _} = error ->
        error
    end
  end

  defp parse(bytes) do
    case Integer.parse(bytes) do
      {level, ""} when level > 0 -> {:ok, level}
      _ -> {:error, :invalid_store_format_level}
    end
  end

  defp query(repo, sql, args), do: repo.query(sql, args, log: false, telemetry_event: nil)
end
