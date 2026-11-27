defmodule ExAgent.Continuation.RecoveryIndex do
  @moduledoc false

  alias ExAgent.Continuation.{Deferral, Record, RunHeader, Storage}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Leases

  # A pass picks up ready and uncertain states created by a previous pass.
  # Only callers asking to wake recovered revisions read the ready range.
  def at(%{"execution" => %{"state" => "ready"}} = record) do
    if RunHeader.status(record) == :ready, do: -2
  end

  def at(%{"execution" => %{"state" => "uncertain"}}), do: -1
  def at(%{"execution" => %{"state" => "claimed", "lease_until" => until_ms}}), do: until_ms

  def at(%{"execution" => %{"state" => "pending"} = execution}) do
    case Deferral.next_timer(execution) do
      {at, _, _} -> at
      nil -> nil
    end
  end

  def at(_), do: nil

  def start(nil, true), do: {-2, ""}
  def start(nil, false), do: {-1, ""}
  def start(position, _include_ready?), do: position

  def encode(nil), do: nil
  def encode({at, key}), do: <<at::signed-64, key::binary>>

  def decode(nil, _namespace), do: {:ok, nil}

  def decode(<<at::signed-64, key::binary>>, namespace) do
    if position?({at, key}, namespace), do: {:ok, {at, key}}, else: {:error, :invalid_scan}
  end

  def decode(_, _), do: {:error, :invalid_scan}

  def position?(nil, _namespace), do: true

  def position?({at, key}, namespace) when is_binary(key),
    do: (at in [-2, -1] or Record.timestamp?(at)) and Storage.scan_position?(key, namespace)

  def position?(_, _), do: false

  def page(rows, namespace, limit, now) do
    {page, lookahead} = Enum.split(rows, limit)

    with {:ok, entries} <-
           ExAgent.Store.Inventory.collect(page, &header(&1, namespace)) do
      {issues, items} = Enum.split_with(entries, &is_map_key(&1, :reason))

      cursor =
        if lookahead != [] do
          {at, key, _} = List.last(page)
          {at, key}
        end

      {:ok, %{items: items, issues: issues, cursor: cursor, now: now}}
    end
  end

  def lease_issue(key, "orphan_lease"), do: %{key: key, reason: :orphan_lease}
  def lease_issue(key, "unexpected_lease"), do: %{key: key, reason: :unexpected_lease}

  def timer_schema_issue, do: %{reason: :store_migration_required, version: 7}

  def valid_issue?(%{reason: :store_migration_required, version: 7} = issue, _namespace),
    do: issue == timer_schema_issue()

  def valid_issue?(%{key: "continuation_lease:" <> root, reason: reason} = issue, namespace)
      when reason in [:orphan_lease, :unexpected_lease],
      do: map_size(issue) == 2 and Storage.scan_position?(root, namespace)

  def valid_issue?(_, _), do: false

  defp header({at, key, {:lease_issue, issue}}, namespace) when at >= 0 do
    report = lease_issue(Leases.key(key), issue)
    if valid_issue?(report, namespace), do: {:ok, report}, else: {:error, :invalid_record}
  end

  defp header({at, "agent:" <> id, bytes}, namespace) do
    with {:ok, {^namespace, :agent, _} = key} <- RuntimeIdentity.decode(id),
         {:ok, item} <- RunHeader.read(bytes, key),
         true <- status?(at, item) do
      {:ok, Map.delete(item, :references)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_record}
    end
  end

  defp header(_, _), do: {:error, :invalid_record}

  defp status?(-2, %{status: :ready}), do: true
  defp status?(-1, %{status: :uncertain}), do: true
  defp status?(at, %{status: :pending, wake_at: at}), do: Record.timestamp?(at)

  defp status?(at, %{status: status}),
    do: Record.timestamp?(at) and status in [:claimed, :executing]
end
