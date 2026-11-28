defmodule ExAgent.Store.Postgres.Retention do
  @moduledoc false
  alias ExAgent.Retention.{Forks, Subject}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Server.Fork
  alias ExAgent.Store.Postgres.Leases

  @now "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"
  @cutoff "floor(extract(epoch FROM statement_timestamp()) * 1000)::bigint"
  @key_prefix "retention_subject:"
  @timed ~S|^sealed_until:[A-Za-z0-9_-]{22}:([1-9][0-9]{0,17})$|
  @timed_family ~S|^forks_erased:\["sealed_until:[A-Za-z0-9_-]{22}:([1-9][0-9]{0,17})","[A-Za-z0-9_-]{22}"\]$|
  @link ~S|^fork:[0-9a-f]{64}:[A-Za-z0-9_-]{22}$|
  @family_generation ~S|^forks:\["[^"]*","[^"]*","([A-Za-z0-9_-]{22})",\[|
  @erased_generation ~S|^forks_erased:\["[^"]*","([A-Za-z0-9_-]{22})"\]$|
  @single ~S"^(open|closing|sealed|(?:closing|sealed|sealed_pending):[A-Za-z0-9_-]{22})$"

  def migration_sql(:up, table) do
    {expiry, forks} = indexes(table)

    [
      """
      CREATE INDEX IF NOT EXISTS #{expiry} ON #{table} ((#{expiry()}), key COLLATE "C")
      WHERE #{subject?()} AND #{expiry()} IS NOT NULL
      """,
      """
      CREATE INDEX IF NOT EXISTS #{forks} ON #{table} (key COLLATE "C")
      WHERE #{fork?()}
      """
    ]
  end

  def migration_sql(:down, table) do
    {expiry, forks} = indexes(table)
    ["DROP INDEX IF EXISTS #{expiry}", "DROP INDEX IF EXISTS #{forks}"]
  end

  def check_schema({_, table, _} = db) do
    {expiry, forks} = indexes(table)

    sql = """
    SELECT count(*) FROM pg_catalog.pg_index AS i
    JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
    WHERE i.indrelid = pg_catalog.to_regclass($1)
      AND idx.relname IN ($2, $3) AND i.indisvalid AND i.indisready AND i.indpred IS NOT NULL
    """

    case query(db, sql, [table, expiry, forks]) do
      {:ok, %{rows: [[2]]}} -> :ok
      {:ok, _} -> {:error, :retention_migration_required}
      {:error, _} = error -> error
    end
  end

  defp indexes(table) do
    suffix = :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    {"exagent_retention_expiry_" <> suffix, "exagent_retention_forks_" <> suffix}
  end

  defp subject?,
    do: ~s|key COLLATE "C" >= '#{@key_prefix}' AND key COLLATE "C" < 'retention_subject;'|

  defp expiry do
    ~s|COALESCE(substring(data COLLATE "C" FROM $marker$#{@timed}$marker$), | <>
      ~s|substring(data COLLATE "C" FROM $marker$#{@timed_family}$marker$))::bigint|
  end

  defp fork?, do: subject?() <> ~s| AND data COLLATE "C" ~ $marker$#{@link}$marker$|

  def purge_expired(db, limit, cursor) do
    with :ok <- check_schema(db),
         {:ok, expired} <- purge_tombstones(db, limit),
         {:ok, {forks, next}} <- purge_orphan_forks(db, limit, cursor) do
      {:ok, {expired + forks, next}}
    end
  end

  defp purge_tombstones({_, table, _} = db, limit) do
    expired = """
    WITH expired AS (
      SELECT key FROM #{table}
      WHERE #{subject?()} AND #{expiry()} IS NOT NULL AND #{expiry()} <= #{@cutoff}
      ORDER BY #{expiry()}, key COLLATE "C" LIMIT $1 FOR UPDATE SKIP LOCKED
    )
    DELETE FROM #{table} AS marker USING expired WHERE marker.key = expired.key
    """

    with {:ok, %{num_rows: count}} <- query(db, expired, [limit]), do: {:ok, count}
  end

  # Page before joining roots so a table full of live links still does bounded
  # work. A locked or newly inserted link can be visited on the next rotation.
  defp purge_orphan_forks({_, table, _} = db, limit, cursor) do
    sql = """
    WITH links AS MATERIALIZED (
      SELECT key, data FROM #{table}
      WHERE #{fork?()} AND key COLLATE "C" > $2
      ORDER BY key COLLATE "C" LIMIT $1
    ), orphaned AS MATERIALIZED (
      SELECT links.key, links.data FROM links
      LEFT JOIN LATERAL (
        SELECT data FROM #{table} AS root
        WHERE root.key = '#{@key_prefix}' || split_part(links.data, ':', 2) LIMIT 1
      ) AS root ON true
      WHERE root.data IS NULL OR root.data COLLATE "C" ~ $3 OR root.data COLLATE "C" ~ $4
         OR COALESCE(substring(root.data COLLATE "C" FROM $5),
                     substring(root.data COLLATE "C" FROM $6)) <> split_part(links.data, ':', 3)
    ), locked AS (
      SELECT current_link.key FROM orphaned
      CROSS JOIN LATERAL (
        SELECT key FROM #{table}
        WHERE key = orphaned.key AND data COLLATE "C" = orphaned.data COLLATE "C"
        LIMIT 1 FOR UPDATE SKIP LOCKED
      ) AS current_link
    ), deleted AS (
      DELETE FROM #{table} AS marker USING locked WHERE marker.key = locked.key RETURNING 1
    )
    SELECT (SELECT count(*) FROM deleted),
           CASE WHEN count(*) = $1 THEN max(key COLLATE "C") ELSE '' END
    FROM links
    """

    with {:ok, %{rows: [[count, next]]}} <-
           query(db, sql, [limit, cursor, @single, @timed, @family_generation, @erased_generation]),
         do: {:ok, {count, next}}
  end

  def admit(db, "agent:" <> id, operation), do: admit_scoped(db, id, operation)
  def admit(db, "session:" <> id, _), do: admit_scoped(db, id, :session_snapshot)
  def admit(_, _, _), do: :ok

  defp admit_scoped(db, id, operation) do
    if RuntimeIdentity.reserved?(id) do
      with {:ok, {_, _, phase}} <- lock_opening(db, id, " FOR SHARE"),
           do: Subject.allow(phase, operation)
    else
      :ok
    end
  end

  # Mutating the pending set shares the family fence with all C7 writers.
  def follow_up_lock(db, id) do
    with {:ok, {_, _, phase}} <- lock_opening(db, id, " FOR UPDATE"),
         do: Subject.allow(phase, :follow_up)
  end

  def discard_fork(db, {namespace, :agent, _} = key, {:agent, id} = physical, generation, read) do
    with {:ok, {root, raw, phase}} <- resolved(db, id, " FOR UPDATE"),
         :ok <- Subject.allow(phase, :fork),
         {:ok, remaining} <- Forks.remove(raw, id, generation),
         :ok <- unused_admission(db, id),
         {:ok, bytes} <- read.(physical),
         documents = Forks.documents(namespace, root, raw),
         :ok <- Fork.check_unused_seed(bytes, key, physical, documents, read),
         :ok <- erase_rows(db, physical, :deleted),
         :ok <- maybe_put_marker(db, id, nil, :sealed),
         :ok <- maybe_put_marker(db, root, raw, remaining) do
      {:ok, :sealed}
    end
  end

  defp unused_admission({_, table, _} = db, id) do
    case query(db, "SELECT 1 FROM #{table} WHERE key = $1", ["admission:" <> id]) do
      {:ok, %{rows: []}} -> :ok
      {:ok, _} -> {:error, :fork_in_use}
      {:error, _} = error -> error
    end
  end

  def status(db, id) do
    with {:ok, {_, _, phase}} <- resolved(db, id, ""),
         do: {:ok, if(phase == :absent, do: :open, else: phase)}
  end

  def fence_info(db, id) do
    with {:ok, {_, raw, phase}} <- resolved(db, id, "") do
      info = Subject.fence_info(Forks.marker(raw), if(phase == :absent, do: :open, else: phase))
      {:ok, if(Forks.fork?(raw, id), do: Map.put(info, :fork?, true), else: info)}
    end
  end

  def documents(db, key, {_, id} = physical, lock) do
    with {:ok, {root, raw, _}} <- resolved(db, id, lock),
         :ok <- Forks.check_kind(raw, key),
         do: {:ok, Forks.documents(key, physical, root, raw)}
  end

  def fence(db, {namespace, _, _} = key, id) do
    with {:ok, {root, raw, phase}} <- lock_opening(db, id, " FOR UPDATE"),
         :ok <- Forks.check_kind(raw, key),
         current = Subject.fence(Forks.marker(raw), phase),
         :ok <- maybe_put_marker(db, root, raw, Forks.replace(raw, current)) do
      info = Subject.fence_info(current, Subject.phase(current, 0))
      {:ok, Forks.owners(info, namespace, root, Forks.children(raw))}
    end
  end

  # This row lock shares the subject boundary with every guarded writer.
  # A writer with a stale SQL snapshot must see the marker or fail serialization.
  def lock_fence(db, id, fence) do
    with {:ok, {_, raw, phase} = subject} <- resolved(db, id, " FOR UPDATE"),
         :ok <- Subject.check_fence(Forks.marker(raw), phase, fence),
         do: {:ok, subject}
  end

  def finish(db, key, physical, {root, raw, _}, expiring?, read) do
    documents = Forks.documents(key, physical, root, raw)

    with :ok <- Forks.check_kind(raw, key),
         {:ok, {outcome, phase, copies, present?}} <- Forks.erasure(documents, read),
         :ok <- erase_documents(db, documents, outcome),
         marker =
           Subject.finish_marker(
             Forks.marker(raw),
             if(present?, do: true),
             outcome,
             phase,
             expiring?
           ),
         :ok <- maybe_put_marker(db, root, raw, Forks.finish(raw, marker, outcome)) do
      {:ok,
       %{
         phase: phase,
         outcome: outcome,
         provider_copies: copies,
         seal: Subject.seal_token(marker)
       }}
    end
  end

  def arm(db, id, token, ttl) do
    with {:ok, {root, raw, _}} <- resolved(db, id, " FOR UPDATE") do
      case Forks.marker(raw) do
        {:sealed, ^token, :pending} ->
          with {:ok, %{rows: [[now]]}} <- query(db, "SELECT " <> @now, []),
               marker = {:sealed, token, now + ttl},
               :ok <- maybe_put_marker(db, root, raw, Forks.replace(raw, marker)),
               do: {:ok, :sealed}

        {:sealed, ^token, expiry} when is_integer(expiry) ->
          {:ok, :sealed}

        _ ->
          {:error, :missing_fence}
      end
    end
  end

  def reserve_fork(db, source, target) do
    with {:ok, {_, target_raw, phase}} <- lock_opening(db, target, " FOR UPDATE"),
         :ok <- Forks.empty_destination?(target_raw),
         :ok <- Subject.allow(phase, :fork),
         {:ok, {root, raw, phase}} <- lock_opening(db, source, " FOR UPDATE"),
         :ok <- Subject.allow(phase, :fork),
         {:ok, family} <- Forks.add(raw, root, target),
         :ok <- maybe_put_marker(db, target, target_raw, Forks.link(family)),
         :ok <- maybe_put_marker(db, root, raw, family) do
      {:ok, Forks.generation(family)}
    end
  end

  defp maybe_put_marker(_, _, previous, previous), do: :ok

  defp maybe_put_marker({_, table, _} = db, id, _, marker) do
    with {:ok, _} <-
           query(db, "UPDATE #{table} SET data = $2 WHERE key = $1", [
             key(id),
             encode_marker(marker)
           ]),
         do: :ok
  end

  defp erase_rows({_, table, _} = db, {:agent, id}, :deleted) do
    physical = "agent:" <> id

    # The foreign keys cascade through the segment and receipt rows.
    with {:ok, _} <-
           query(db, "DELETE FROM #{table} WHERE key IN ($1, $2, $3)", [
             physical,
             "admission:" <> id,
             Leases.key(physical)
           ]),
         do: :ok
  end

  defp erase_rows({_, table, _} = db, {:session, id}, :deleted) do
    with {:ok, _} <- query(db, "DELETE FROM #{table} WHERE key = $1", ["session:" <> id]),
         do: :ok
  end

  defp erase_rows(_, _, {:retained, _}), do: :ok

  defp erase_documents(db, documents, outcome) do
    Enum.reduce_while(documents, :ok, fn {_, physical}, :ok ->
      case erase_rows(db, physical, outcome) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp lock_opening(db, id, lock) do
    with {:ok, {raw, phase}} <- locked_marker(db, id, lock),
         do: resolve(db, id, raw, phase, lock)
  end

  defp locked_marker({_, table, _} = db, id, lock) do
    case marker(db, id, lock) do
      {:ok, {:open, :absent}} ->
        sql = "INSERT INTO #{table} (key, data) VALUES ($1, 'open') ON CONFLICT (key) DO NOTHING"
        # A competing insert can lose its expired row to maintenance before
        # we lock it. Retry the lookup until the write has a subject lock.
        with {:ok, _} <- query(db, sql, [key(id)]), do: locked_marker(db, id, lock)

      result ->
        result
    end
  end

  defp resolved(db, id, lock) do
    with {:ok, {raw, phase}} <- marker(db, id, lock),
         do: resolve(db, id, raw, phase, lock)
  end

  defp resolve(db, id, raw, phase, lock) do
    Forks.resolve(raw, phase, id, &marker(db, &1, lock))
  end

  defp marker({_, table, _} = db, id, lock) do
    case query(db, "SELECT data FROM #{table} WHERE key = $1#{lock}", [key(id)]) do
      {:ok, %{rows: []}} -> {:ok, {:open, :absent}}
      {:ok, %{rows: [[data]]}} -> decode_subject(data, db, id)
      {:ok, _} -> {:error, :invalid_retention_marker}
      {:error, _} = error -> error
    end
  end

  defp encode_marker({:fork, hash, generation}), do: "fork:" <> hash <> ":" <> generation

  defp encode_marker({:family, marker, root, generation, children}),
    do: "forks:" <> Jason.encode!([encode_marker(marker), root, generation, children])

  defp encode_marker({:erased_family, marker, generation}),
    do: "forks_erased:" <> Jason.encode!([encode_marker(marker), generation])

  defp encode_marker({:sealed, token, :pending}), do: "sealed_pending:" <> token

  defp encode_marker({:sealed, token, expiry}) when is_integer(expiry),
    do: "sealed_until:" <> token <> ":" <> Integer.to_string(expiry)

  defp encode_marker({phase, token, nil}), do: Atom.to_string(phase) <> ":" <> token
  defp encode_marker(phase), do: Atom.to_string(phase)

  defp decode_subject(
         "fork:" <> <<hash::binary-size(64), ":", generation::binary-size(22)>>,
         _,
         _
       ),
       do: {:ok, {{:fork, hash, generation}, :linked}}

  defp decode_subject("forks:" <> data, db, id) do
    case Jason.decode(data) do
      {:ok, [marker, root, <<generation::binary-size(22)>>, children]} when is_binary(root) ->
        with true <-
               (key(root) == key(id) and Forks.family?(root, children)) or
                 {:error, :invalid_retention_marker},
             {:ok, {marker, phase}} <- decode_marker(marker, db),
             do: {:ok, {{:family, marker, root, generation, children}, phase}}

      _ ->
        {:error, :invalid_retention_marker}
    end
  end

  defp decode_subject("forks_erased:" <> data, db, _) do
    with {:ok, [encoded, <<generation::binary-size(22)>>]} <- Jason.decode(data),
         {:ok, {{:sealed, _, _} = marker, phase}} <- decode_marker(encoded, db) do
      {:ok, {{:erased_family, marker, generation}, phase}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_retention_marker}
    end
  end

  defp decode_subject(data, db, _), do: decode_marker(data, db)

  for phase <- [:open, :closing, :sealed] do
    defp decode_marker(unquote(Atom.to_string(phase)), _),
      do: {:ok, {unquote(phase), unquote(phase)}}
  end

  defp decode_marker("closing:" <> <<token::binary-size(22)>>, _),
    do: {:ok, {{:closing, token, nil}, :closing}}

  defp decode_marker("sealed:" <> <<token::binary-size(22)>>, _),
    do: {:ok, {{:sealed, token, nil}, :sealed}}

  defp decode_marker("sealed_pending:" <> <<token::binary-size(22)>>, _),
    do: {:ok, {{:sealed, token, :pending}, :sealed}}

  defp decode_marker("sealed_until:" <> <<token::binary-size(22), ":", data::binary>>, db) do
    with {expires, ""} when expires > 0 <- Integer.parse(data),
         {:ok, %{rows: [[now]]}} <- query(db, "SELECT " <> @now, []) do
      marker = {:sealed, token, expires}
      {:ok, {marker, Subject.phase(marker, now)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_retention_marker}
    end
  end

  defp decode_marker(_, _), do: {:error, :invalid_retention_marker}

  defp key({:hash, hash}), do: @key_prefix <> hash
  defp key(id), do: key({:hash, Subject.key(id)})

  defp query({repo, _, _}, sql, params),
    do: repo.query(sql, params, log: false, telemetry_event: nil)
end
