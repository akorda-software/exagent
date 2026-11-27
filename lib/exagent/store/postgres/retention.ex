defmodule ExAgent.Store.Postgres.Retention do
  @moduledoc false
  alias ExAgent.Retention.Subject
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Leases

  @now "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"

  def admit(db, "agent:" <> id, operation), do: admit_scoped(db, id, operation)
  def admit(db, "session:" <> id, _), do: admit_scoped(db, id, :session_snapshot)
  def admit(_, _, _), do: :ok

  defp admit_scoped(db, id, operation) do
    if RuntimeIdentity.reserved?(id) do
      key = key(id)

      with {:ok, phase} <- locked_phase(db, key), do: Subject.allow(phase, operation)
    else
      :ok
    end
  end

  def status(db, id), do: phase(db, key(id), "")

  def fence_info(db, id) do
    with {:ok, {marker, phase}} <- marker(db, key(id), "") do
      {:ok, Subject.fence_info(marker, if(phase == :absent, do: :open, else: phase))}
    end
  end

  def fence({_, table, _} = db, id) do
    key = key(id)

    sql = """
    INSERT INTO #{table} (key, data) VALUES ($1, 'open')
    ON CONFLICT (key) DO NOTHING
    """

    with {:ok, _} <- query(db, sql, [key]),
         {:ok, {previous, phase}} <- marker(db, key, " FOR UPDATE"),
         current = Subject.fence(previous, phase),
         :ok <- maybe_put_marker(db, id, previous, current) do
      {:ok, Subject.fence_info(current, Subject.phase(current, 0))}
    end
  end

  # This row lock shares the subject boundary with every guarded writer.
  # A writer with a stale SQL snapshot must see the marker or fail serialization.
  def lock_fence(db, id, fence) do
    with {:ok, {marker, phase}} <- marker(db, key(id), " FOR UPDATE"),
         :ok <- Subject.check_fence(marker, phase, fence),
         do: {:ok, marker}
  end

  def finish(db, {_, id} = physical, data, previous, expiring?) do
    {outcome, phase} = Subject.erasure(data)
    copies = ExAgent.Retention.Inventory.provider_copies(data)

    marker = Subject.finish_marker(previous, data, outcome, phase, expiring?)

    with :ok <- erase_rows(db, physical, outcome),
         :ok <- maybe_put_marker(db, id, previous, marker) do
      {:ok,
       %{
         phase: phase,
         outcome: outcome,
         provider_copies: copies,
         seal: Subject.seal_token(marker)
       }}
    end
  end

  def arm({_, table, _} = db, id, token, ttl) do
    sql = """
    UPDATE #{table} SET data = 'sealed_until:' || $3::text || ':' || (#{@now} + $4::bigint)::text
    WHERE key = $1 AND data = $2
    """

    case query(db, sql, [key(id), encode_marker({:sealed, token, :pending}), token, ttl]) do
      {:ok, %{num_rows: 1}} -> {:ok, :sealed}
      {:ok, %{num_rows: 0}} -> confirm_expiry(db, id, token)
      {:error, _} = error -> error
    end
  end

  defp confirm_expiry(db, id, token) do
    case marker(db, key(id), "") do
      {:ok, {{:sealed, ^token, expiry}, _}} when is_integer(expiry) -> {:ok, :sealed}
      {:ok, _} -> {:error, :missing_fence}
      {:error, _} = error -> error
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

  defp phase(db, key, lock, missing \\ :open) do
    case marker(db, key, lock) do
      {:ok, {:open, :absent}} -> {:ok, missing}
      {:ok, {_, phase}} -> {:ok, phase}
      error -> error
    end
  end

  defp marker({_, table, _} = db, key, lock) do
    case query(db, "SELECT data FROM #{table} WHERE key = $1#{lock}", [key]) do
      {:ok, %{rows: []}} -> {:ok, {:open, :absent}}
      {:ok, %{rows: [[data]]}} -> decode_marker(data, db)
      {:ok, _} -> {:error, :invalid_retention_marker}
      {:error, _} = error -> error
    end
  end

  defp encode_marker({:sealed, token, :pending}), do: "sealed_pending:" <> token

  defp encode_marker({:sealed, token, expiry}) when is_integer(expiry),
    do: "sealed_until:" <> token <> ":" <> Integer.to_string(expiry)

  defp encode_marker({phase, token, nil}), do: Atom.to_string(phase) <> ":" <> token
  defp encode_marker(phase), do: Atom.to_string(phase)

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

  defp key(id), do: "retention_subject:" <> Subject.key(id)

  defp query({repo, _, _}, sql, params),
    do: repo.query(sql, params, log: false, telemetry_event: nil)
end
