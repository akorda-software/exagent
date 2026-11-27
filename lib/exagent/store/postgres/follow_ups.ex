defmodule ExAgent.Store.Postgres.FollowUps do
  @moduledoc false

  alias ExAgent.Store.FollowUps

  @table "exagent_follow_ups"
  @now "floor(extract(epoch FROM statement_timestamp()) * 1000)::bigint"

  def table, do: @table

  def migration_sql do
    [
      """
      CREATE TABLE #{@table} (
        store_table text NOT NULL,
        namespace_key text NOT NULL,
        subject text NOT NULL,
        id text NOT NULL,
        retry_at bigint NOT NULL CHECK (retry_at >= 0),
        topic text NOT NULL CHECK (octet_length(topic) BETWEEN 1 AND 2048),
        PRIMARY KEY (store_table, namespace_key, id)
      )
      """,
      "CREATE INDEX exagent_follow_ups_subject ON #{@table} (store_table, subject, retry_at, id)",
      "CREATE INDEX exagent_follow_ups_due ON #{@table} (store_table, namespace_key, retry_at, id)"
    ]
  end

  def access(db, namespace, {:schedule, row, cap, delays}, now) do
    case access(db, namespace, {:find, row.id}, now) do
      {:ok, ^row} ->
        {:ok, row}

      {:ok, _} ->
        {:error, :follow_up_conflict}

      {:error, :not_found} ->
        with :ok <- FollowUps.check_time(row.retry_at, now, delays),
             :ok <- check_room(db, row.subject, cap),
             {:ok, _} <-
               query(
                 db,
                 "INSERT INTO #{@table} (store_table, namespace_key, subject, id, retry_at, topic) " <>
                   "VALUES ($1, $2, $3, $4, $5, $6)",
                 [namespace_key(namespace), row.subject, row.id, row.retry_at, row.topic]
               ) do
          {:ok, row}
        end

      {:error, _} = error ->
        error
    end
  end

  def access(db, namespace, {:list, subject}, _now) do
    sql = """
    SELECT subject, id, retry_at, topic FROM #{@table}
    WHERE store_table = $1 AND subject = $2
    ORDER BY retry_at, id
    """

    rows(db, namespace, sql, [subject])
  end

  def access(db, namespace, {:find, id}, _now) do
    sql = """
    SELECT subject, id, retry_at, topic FROM #{@table}
    WHERE store_table = $1 AND namespace_key = $2 AND id = $3
    """

    case rows(db, namespace, sql, [namespace_key(namespace), id]) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, :not_found}
      error -> error
    end
  end

  def access(db, _namespace, {:cancel, subject, id}, _now) do
    with {:ok, count} <- delete(db, subject, id, nil), do: {:ok, count == 1}
  end

  def access(db, _namespace, {:cancel_all, subject}, _now) do
    sql = "DELETE FROM #{@table} WHERE store_table = $1 AND subject = $2"
    with {:ok, result} <- query(db, sql, [subject]), do: {:ok, result.num_rows}
  end

  def access(db, namespace, {:due, cursor, limit}, _now) do
    {at, id} = cursor || {-1, ""}

    sql = """
    SELECT subject, id, retry_at, topic FROM #{@table}
    WHERE store_table = $1 AND namespace_key = $2 AND retry_at <= #{@now}
      AND (retry_at, id) > ($3, $4)
    ORDER BY retry_at, id LIMIT $5
    """

    with {:ok, rows} <- rows(db, namespace, sql, [namespace_key(namespace), at, id, limit + 1]),
         do: {:ok, FollowUps.page(rows, limit)}
  end

  def consume(_db, _subject, nil, _now), do: :ok

  def consume(db, subject, {:cancel, id}, _now) do
    with {:ok, _} <- delete(db, subject, id, nil), do: :ok
  end

  def consume(db, subject, {:start, id}, now) do
    case delete(db, subject, id, now) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :follow_up_not_pending}
      error -> error
    end
  end

  def inventory(db, documents) do
    sql = "SELECT id FROM #{@table} WHERE store_table = $1 AND subject = ANY($2)"

    with_optional_table(db, documents, [], fn subjects ->
      with {:ok, %{rows: rows}} <- query(db, sql, [subjects]),
           do: {:ok, for([id] <- rows, do: {:job, id})}
    end)
  end

  def erase(db, documents) do
    sql = "DELETE FROM #{@table} WHERE store_table = $1 AND subject = ANY($2) RETURNING id"

    with_optional_table(db, documents, [], fn subjects ->
      with {:ok, %{rows: rows}} <- query(db, sql, [subjects]),
           do: {:ok, Enum.sort(for([id] <- rows, do: id))}
    end)
  end

  def check_schema(db) do
    case present?(db) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :follow_up_migration_required}
      error -> error
    end
  end

  defp with_optional_table(db, documents, fallback, fun) do
    subjects = for {{_, :agent, _}, {:agent, subject}} <- documents, do: subject

    with [_ | _] <- subjects,
         {:ok, true} <- present?(db) do
      fun.(subjects)
    else
      [] -> {:ok, fallback}
      {:ok, false} -> {:ok, fallback}
      error -> error
    end
  end

  defp present?({repo, _, _}) do
    sql = """
    SELECT count(*) = 6
    FROM pg_catalog.pg_attribute
    WHERE attrelid = to_regclass(quote_ident(current_schema()) || '.#{@table}')
      AND attname IN ('store_table', 'namespace_key', 'subject', 'id', 'retry_at', 'topic')
      AND NOT attisdropped
    """

    with {:ok, %{rows: [[present?]]}} <- repo.query(sql, [], log: false, telemetry_event: nil),
         do: {:ok, present?}
  end

  defp check_room(db, subject, cap) do
    sql = """
    SELECT count(*) FROM (
      SELECT 1 FROM #{@table} WHERE store_table = $1 AND subject = $2 LIMIT $3
    ) AS pending
    """

    with {:ok, %{rows: [[count]]}} <- query(db, sql, [subject, cap]) do
      if count < cap, do: :ok, else: {:error, :follow_up_limit}
    end
  end

  defp delete(db, subject, id, horizon) do
    sql = """
    DELETE FROM #{@table} WHERE store_table = $1 AND subject = $2 AND id = $3
      AND ($4::bigint IS NULL OR retry_at <= $4)
    """

    with {:ok, result} <- query(db, sql, [subject, id, horizon]), do: {:ok, result.num_rows}
  end

  defp rows(db, namespace, sql, params) do
    with {:ok, %{rows: rows}} <- query(db, sql, params) do
      ExAgent.Store.Inventory.collect(rows, fn [subject, id, at, topic] ->
        FollowUps.row(namespace, subject, id, at, topic)
      end)
    end
  end

  # PostgreSQL text cannot hold a literal NUL, which a scoped Store ID can.
  defp namespace_key(namespace),
    do: :crypto.hash(:sha256, namespace) |> Base.encode16(case: :lower)

  defp query({repo, table, _}, sql, params) do
    case repo.query(sql, [table | params], log: false, telemetry_event: nil) do
      {:error, %{postgres: %{code: :undefined_table}}} -> {:error, :follow_up_migration_required}
      result -> result
    end
  end
end
