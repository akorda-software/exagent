defmodule ExAgent.Continuation.RunHeader do
  @moduledoc false

  alias ExAgent.Continuation.{Approval, Deferral, Record}
  alias ExAgent.Store.Format

  @base_version 1
  @census_version 2
  @stored_statuses ~w(pending uncertain completed failed denied expired cancelled)a
  @statuses @stored_statuses ++ [:claimed, :executing, :ready, :approved]
  @open_statuses [:pending, :ready, :approved, :claimed, :executing, :uncertain]

  def statuses, do: @statuses
  def open?(status), do: status in @open_statuses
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

    # PostgreSQL recovery reads the fixed status at offset 5.
    fields = [
      @census_version,
      record["key"],
      record["record_id"],
      summary.revision,
      summary.updated_at,
      Atom.to_string(summary.status),
      summary.pending,
      segmented?,
      references(record, summary.status)
    ]

    # A timer extends the census header at offset 9. Existing headers carry
    # the same bytes and the index can read all three shapes.
    fields =
      case Deferral.next_timer(record["execution"]) do
        {at, _, _} -> fields ++ [at]
        nil -> fields
      end

    Jason.encode!(fields)
  end

  defp references(%{"execution" => execution} = record, status) do
    adoption = if not open?(status), do: Record.adopted_binding(record)

    case adoption do
      nil -> execution_references(record, execution)
      binding -> [reference("agent", binding)]
    end
  end

  defp execution_references(record, execution) do
    runtime = execution["progress"]["runtime"]

    kind =
      case {record["record_version"], runtime && runtime["frame_version"]} do
        {2, 11} -> "flow"
        {2, _} -> "composition"
        _ -> "agent"
      end

    children = Map.values(Record.tree_children(execution))
    steps = workflow_steps(runtime)

    [reference(kind, execution) | Enum.map(children ++ steps, &reference("agent", &1))]
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp workflow_steps(%{"frame_version" => version, "binding" => %{"steps" => steps}})
       when version in [10, 11], do: steps

  defp workflow_steps(%{"frame_version" => 11, "binding" => %{"template" => step}}), do: [step]
  defp workflow_steps(_), do: []

  defp reference(kind, node), do: [kind, node["definition"], node["policy"], node["model_ref"]]

  def read(:snapshot, _), do: :skip
  def read(nil, _), do: {:error, :run_header_missing}

  def read(bytes, {namespace, :agent, id}) when is_binary(bytes) do
    with {:ok, [version | _] = fields} when is_integer(version) <- Jason.decode(bytes),
         :ok <- Format.read_version(:run_header, version, @census_version),
         {:ok,
          [[^namespace, "agent", ^id], lifetime, revision, updated, state, pending, segmented?],
          refs, wake_at} <-
           decode(fields),
         true <- Record.text?(lifetime) and is_boolean(segmented?),
         header = %{
           id: id,
           revision: revision,
           updated_at: updated,
           status: parse_status(state, @statuses),
           pending: pending
         },
         header = if(refs, do: Map.put(header, :references, refs), else: header),
         header = if(wake_at, do: Map.put(header, :wake_at, wake_at), else: header),
         true <- valid_header?(header) do
      {:ok, header}
    else
      {:error, {:unsupported_store_format, _, _, _}} = error -> error
      _ -> {:error, :invalid_record}
    end
  end

  def read(_, _), do: {:error, :invalid_record}

  defp decode([@base_version | fields]), do: {:ok, fields, nil, nil}

  defp decode([@census_version, key, lifetime, revision, time, state, pending, segments, refs])
       when is_list(refs),
       do: {:ok, [key, lifetime, revision, time, state, pending, segments], refs, nil}

  defp decode([
         @census_version,
         key,
         lifetime,
         revision,
         time,
         "pending",
         pending,
         segments,
         refs,
         at
       ])
       when is_list(refs) and is_integer(at),
       do: {:ok, [key, lifetime, revision, time, "pending", pending, segments], refs, at}

  defp decode(_), do: {:error, :invalid_record}

  def valid_header?(%{references: refs} = header) do
    valid_recovery_header?(Map.delete(header, :references)) and
      is_list(refs) and refs != [] and Enum.all?(refs, &valid_reference?/1) and
      refs == Enum.uniq(refs)
  end

  def valid_header?(header), do: valid_summary?(header)

  def valid_recovery_header?(%{status: :pending, wake_at: at, pending: count} = header),
    do:
      is_integer(count) and count > 0 and Record.timestamp?(at) and
        valid_summary?(Map.delete(header, :wake_at))

  def valid_recovery_header?(header), do: valid_summary?(header)

  defp valid_reference?(["agent", definition, policy, model]),
    do: Record.reference?(definition) and Record.reference?(policy) and Record.reference?(model)

  defp valid_reference?([kind, definition, policy, nil]) when kind in ["composition", "flow"],
    do: Record.reference?(definition) and Record.reference?(policy)

  defp valid_reference?(_), do: false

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

  def verify(stored, expected, _) when is_binary(stored) and is_binary(expected) do
    with {:ok, [@census_version | fields]} when length(fields) == 8 <- Jason.decode(expected),
         true <- stored == Jason.encode!([@base_version | Enum.drop(fields, -1)]) do
      :ok
    else
      _ -> {:error, :invalid_record}
    end
  end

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
           receipt["operation"] in ~w(decide supply_result supply_input)
       end),
       do: :approved,
       else: :ready
  end

  def status(%{"execution" => %{"state" => state}}), do: stored_status(state)

  defp parse_status(value, statuses), do: Enum.find(statuses, &(Atom.to_string(&1) == value))
end
