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

  defp scan_row(id, binary, namespace) do
    case RuntimeIdentity.decode(id) do
      {:ok, {^namespace, :agent, _} = key} ->
        case record(binary, key) do
          {:error, :legacy_snapshot} -> {:ok, nil}
          result -> result
        end

      _ ->
        {:ok, nil}
    end
  end

  def scan_query(namespace, query) when is_binary(namespace) and is_map(query) do
    limit = Map.get(query, :limit, 50)
    after_key = Map.get(query, :after)

    if Enum.all?(Map.keys(query), &(&1 in [:limit, :after])) and
         is_integer(limit) and limit in 1..100 and
         RuntimeIdentity.validate(namespace, "") == :ok and scan_position?(after_key, namespace),
       do: {:ok, {limit, after_key}},
       else: {:error, :invalid_scan}
  end

  def scan_query(_, _), do: {:error, :invalid_scan}

  def physical({kind, id}), do: Atom.to_string(kind) <> ":" <> id
  def scan_position?(nil, _), do: true

  def scan_position?("agent:" <> id, namespace),
    do: match?({:ok, {^namespace, :agent, _}}, RuntimeIdentity.decode(id))

  def scan_position?(_, _), do: false

  def page(rows, namespace, cursor) do
    with {:ok, records} <-
           ExAgent.Store.Inventory.collect(rows, fn
             {"agent:" <> id, binary} ->
               case scan_row(id, binary, namespace) do
                 {:ok, nil} -> :skip
                 result -> result
               end

             _ ->
               {:error, :invalid_store_return}
           end) do
      {:ok, %{records: records, cursor: cursor}}
    end
  end
end
