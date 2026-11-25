defmodule ExAgent.Continuation.Storage do
  @moduledoc false
  alias ExAgent.Continuation.Record
  alias ExAgent.{RuntimeIdentity, SnapshotData}
  alias ExAgent.Server.Snapshot
  alias ExAgent.Session.Snapshot, as: SessionSnapshot

  def record(nil, _), do: {:ok, nil}
  def record(binary, key), do: Record.decode_stored(binary, key)

  # Used within the SAME write lock/transaction as the legacy mutation.
  def legacy_writable(nil), do: :ok

  def legacy_writable(binary) do
    case Jason.decode(binary) do
      {:ok, map} when is_map(map) -> legacy_map(map)
      _ -> {:error, :invalid_snapshot}
    end
  end

  defp legacy_map(%{"record_version" => _}), do: {:error, :atomic_record_required}
  defp legacy_map(_map), do: :ok

  def snapshot(nil, _kind, _id), do: {:error, :invalid_snapshot}

  def snapshot(iodata, kind, id) do
    # Invalid backend iodata is reported by the Store before codec validation.
    binary = IO.iodata_to_binary(iodata)
    codec = if kind == :agent, do: Snapshot, else: SessionSnapshot

    decoded =
      SnapshotData.decode(binary, fn map ->
        with :ok <- legacy_map(map), do: codec.from_map(map)
      end)

    with {:ok, snapshot} <- decoded, do: Record.validate_decoded_snapshot(snapshot, id)
  end

  def encode_snapshot(%Snapshot{} = snap),
    do: checked_bytes(Snapshot.serialize(snap), :agent, snap.agent_id)

  def encode_snapshot(%SessionSnapshot{} = snap),
    do: checked_bytes(SessionSnapshot.serialize(snap), :session, snap.session_id)

  defp checked_bytes(binary, kind, id) do
    with {:ok, _} <- snapshot(binary, kind, id), do: {:ok, binary}
  end

  def scan_row(kind, id, binary, namespace) do
    case RuntimeIdentity.decode(id) do
      {:ok, {^namespace, ^kind, _}} when binary == :not_projected ->
        {:error, :invalid_record}

      {:ok, {^namespace, ^kind, _} = key} ->
        case record(binary, key) do
          {:error, :legacy_snapshot} -> {:ok, nil}
          result -> result
        end

      _ ->
        {:ok, nil}
    end
  end

  def scan_query(query) when is_map(query) do
    limit = Map.get(query, :limit, 50)
    after_key = Map.get(query, :after)

    if Enum.all?(Map.keys(query), &(&1 in [:limit, :after])) and
         is_integer(limit) and limit in 1..100 and
         (is_nil(after_key) or is_binary(after_key)),
       do: {:ok, {limit, after_key}},
       else: {:error, :invalid_scan}
  end

  def scan_query(_), do: {:error, :invalid_scan}

  def physical({kind, id}), do: Atom.to_string(kind) <> ":" <> id
  def physical_parts("agent:" <> id), do: {:agent, id}
  def physical_parts("session:" <> id), do: {:session, id}
  def physical_parts("admission:" <> id), do: {:admission, id}
  def physical_parts(_), do: nil

  def page(rows, namespace, cursor) do
    Enum.reduce_while(rows, {:ok, []}, fn {physical, binary}, {:ok, acc} ->
      case physical_parts(physical) do
        {kind, id} ->
          case scan_row(kind, id, binary, namespace) do
            {:ok, nil} -> {:cont, {:ok, acc}}
            {:ok, record} -> {:cont, {:ok, [record | acc]}}
            {:error, _} = error -> {:halt, error}
          end

        nil ->
          {:cont, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, %{records: Enum.reverse(records), cursor: cursor}}
      error -> error
    end
  end
end
