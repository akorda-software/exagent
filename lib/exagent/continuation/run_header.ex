defmodule ExAgent.Continuation.RunHeader do
  @moduledoc false

  alias ExAgent.Continuation.{Approval, Deferral, Record}

  @version 1
  @stored_statuses ~w(pending uncertain completed failed denied expired cancelled)a
  @statuses @stored_statuses ++ [:claimed, :executing, :ready, :approved]

  def statuses, do: @statuses
  def stored_status(state), do: parse_status(state, [:claimed, :ready | @stored_statuses])

  def summary(%{"key" => [_, "agent", id]} = record) do
    %{
      id: id,
      revision: record["revision"],
      updated_at: record["updated_at"],
      status: status(record),
      pending: pending_count(record)
    }
  end

  def encode(record, segmented?) do
    summary = summary(record)

    Jason.encode!([
      @version,
      record["key"],
      record["record_id"],
      summary.revision,
      summary.updated_at,
      Atom.to_string(summary.status),
      summary.pending,
      segmented?
    ])
  end

  def read(:snapshot, _, _), do: :skip
  def read(nil, _, _), do: {:error, :run_header_missing}

  def read(bytes, {namespace, :agent, id}, segments?) when is_binary(bytes) do
    with {:ok,
          [
            @version,
            [^namespace, "agent", ^id],
            lifetime,
            revision,
            updated,
            state,
            pending,
            segmented?
          ]} <-
           Jason.decode(bytes),
         true <- Record.text?(lifetime) and is_boolean(segmented?),
         header = %{
           id: id,
           revision: revision,
           updated_at: updated,
           status: parse_status(state, @statuses),
           pending: pending
         },
         true <- valid_summary?(header) do
      if segmented? and not segments?,
        do: {:error, {:store_option_required, :segments, true}},
        else: {:ok, header}
    else
      _ -> {:error, :invalid_record}
    end
  end

  def read(_, _, _), do: {:error, :invalid_record}

  def valid_summary?(
        %{id: id, revision: revision, updated_at: updated, status: status, pending: pending} =
          summary
      ) do
    map_size(summary) == 5 and Record.text?(id) and Record.positive?(revision) and
      Record.timestamp?(updated) and status in @statuses and is_integer(pending) and pending >= 0
  end

  def valid_summary?(_), do: false

  # Binary projections come from a validated journal. Its key already satisfies
  # the C7 limits, unlike the physical key of a standalone snapshot.
  def verify(nil, expected, {namespace, :agent, id}) when is_binary(expected),
    do: {:error, {:run_header_missing, %{namespace: namespace, id: id}}}

  def verify(nil, :snapshot, _), do: {:error, :run_header_missing}
  def verify(value, value, _), do: :ok
  def verify(_, _, _), do: {:error, :invalid_record}

  def open_approvals(%{"execution" => %{"state" => "pending"} = execution}),
    do:
      execution["progress"]
      |> Map.get("approvals", %{})
      |> Enum.sort()
      |> Enum.reject(&Approval.decided?(elem(&1, 1)))

  def open_approvals(_), do: []

  def open_deferrals(%{
        "record_version" => 1,
        "execution" => %{"state" => "pending"} = execution
      }),
      do: Deferral.open(execution)

  def open_deferrals(%{
        "record_version" => 1,
        "execution" => %{"state" => "uncertain"} = execution
      }),
      do: Deferral.unconfirmed(execution)

  def open_deferrals(_), do: []

  def pending_count(record), do: length(open_approvals(record)) + length(open_deferrals(record))

  def status(%{"execution" => %{"state" => "claimed"} = execution}) do
    if Record.unresolved?(execution), do: :executing, else: :claimed
  end

  def status(%{"execution" => %{"state" => "ready"}} = record) do
    if Enum.any?(record["receipts"], fn {_, receipt} ->
         receipt["revision"] == record["revision"] and
           receipt["operation"] in ~w(decide supply_result)
       end),
       do: :approved,
       else: :ready
  end

  def status(%{"execution" => %{"state" => state}}), do: stored_status(state)

  defp parse_status(value, statuses), do: Enum.find(statuses, &(Atom.to_string(&1) == value))
end
