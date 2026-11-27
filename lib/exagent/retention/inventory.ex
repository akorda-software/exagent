defmodule ExAgent.Retention.Inventory do
  @moduledoc false

  alias ExAgent.{Message, Store}
  alias ExAgent.Continuation.{FailureEvidence, Frame, JobAdmission, Record, RunHeader}
  alias ExAgent.Message.{FileReference, Part, Request, Response}
  alias ExAgent.Retention.Subject
  alias ExAgent.Server.Snapshot
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Store.Cursor
  alias ExAgent.Tool.OutputLimit

  def list(store, opts) do
    label = "Retention.inventory"
    {store, kind, id} = Subject.validate!(store, opts[:kind], opts[:id], label)
    {:ok, _, store_key, namespace} = Store.scope_parts(store)

    with {:ok, items} when is_list(items) <- Subject.access(store, kind, id, :inventory) do
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(items, [:deterministic]))
      query = {:retention_inventory, kind, id, digest}

      with {:ok, position} <- Cursor.decode(opts[:after], store_key, namespace, query),
           {:ok, offset} <- offset(position) do
        page(items, offset, opts[:limit], store_key, namespace, query)
      end
    else
      {:ok, _} -> {:error, :invalid_store_return}
      {:error, _} = error -> error
    end
  end

  defp offset(nil), do: {:ok, 0}
  defp offset(<<n::32>>), do: {:ok, n}
  defp offset(_), do: {:error, :invalid_scan}

  defp page(items, offset, limit, store, namespace, query) do
    {page, rest} = items |> Enum.drop(offset) |> Enum.split(limit)
    cursor = if rest != [], do: Cursor.encode(<<offset + limit::32>>, store, namespace, query)
    {:ok, %{items: page, cursor: cursor}}
  end

  def entries(%SessionSnapshot{continuations: continuations}) do
    Enum.flat_map(continuations, fn item ->
      %{"id" => id, "namespace" => namespace} = item["binding"]
      run_id = (item["pending"] || item["consumed"] || %{})["run_id"]
      rows = [{:continuation, %{namespace: namespace, id: id, run_id: run_id}}]
      if run_id, do: [{:run, run_id} | rows], else: rows
    end)
    |> unique()
  end

  def entries(data) do
    (journal_entries(data) ++ Enum.flat_map(histories(data), &history_entries/1))
    |> unique()
  end

  def provider_copies(data) do
    copies =
      for {_, messages} <- histories(data),
          message <- messages,
          copy <- message_copies(message),
          do: copy

    unique(copies)
  end

  def normalize_copy(%{kind: kind, provider: provider, id: id} = copy)
      when kind in [:file, :response] and map_size(copy) == 3 do
    with {:ok, file} <- FileReference.new(provider, id, "text/plain", 1) do
      {:ok, %{kind: kind, provider: file["provider"], id: :binary.copy(id)}}
    end
  end

  def normalize_copy(_), do: {:error, :invalid_provider_copy}

  defp journal_entries(%Record.Checked{record: record}) do
    execution = record["execution"]
    children = Record.tree_children(execution)
    runs = Enum.map(Map.keys(children), &{:run, &1})
    previous = Enum.map(record["receipts"], fn {_, receipt} -> {:run, receipt["run_id"]} end)
    jobs = if JobAdmission.job?(record), do: [{:job, List.last(record["key"])}], else: []

    root = {execution["run_id"], execution["progress"]["runtime"]}
    failure = {execution["run_id"], execution["progress"]["failure_evidence"]}
    leaves = Enum.map(children, fn {run, child} -> {run, child["frame"]} end)
    outcomes = Enum.flat_map([root, failure | leaves], &tool_entries/1)

    [{:run, execution["run_id"]} | runs ++ previous ++ jobs ++ outcomes ++ deferrals(record)]
  end

  defp journal_entries(_), do: []

  defp deferrals(record) do
    for {id, effect} <- RunHeader.open_deferrals(record) do
      data = effect["outcome"]["data"]

      entry = %{
        id: id,
        run_id: effect["intent"]["payload"]["run_id"],
        kind: String.to_existing_atom(data["kind"])
      }

      {:deferral, if(data["wake_at"], do: Map.put(entry, :wake_at, data["wake_at"]), else: entry)}
    end
  end

  defp tool_entries({run, %{"outcomes" => outcomes} = frame}) do
    Enum.reduce(outcomes, [], fn {id, _}, rows ->
      frame |> Frame.outcome_evidence(id) |> part_entries(run, rows)
    end)
  end

  defp tool_entries(_), do: []

  defp histories(%Record.Checked{record: record, history: history, child_histories: checked}) do
    execution = record["execution"]

    children =
      Enum.map(Record.tree_children(execution), fn {id, node} ->
        {id, Map.get_lazy(checked, id, fn -> child_history(node) end)}
      end)

    {:ok, turn} = FailureEvidence.turn(execution["progress"]["failure_evidence"])
    [{execution["run_id"], (history || []) ++ turn} | children]
  end

  defp histories(%Snapshot{} = snapshot) do
    {:ok, messages} = Snapshot.messages(snapshot)
    [{nil, messages}]
  end

  defp histories(_), do: []

  defp child_history(%{"snapshot" => %{"message_history" => history}}) when is_binary(history) do
    {:ok, messages} = Message.from_json(history)
    messages
  end

  defp child_history(_), do: []

  defp history_entries({initial_run, messages}) do
    {_, rows} =
      Enum.reduce(messages, {initial_run, []}, fn
        %Request{run_id: id, parts: parts} = message, {run, rows} ->
          run = id || run
          rows = if Record.text?(id), do: [{:run, id} | rows], else: rows

          {run, Enum.reduce(parts, tagged_copies(message) ++ rows, &part_entries(&1, run, &2))}

        %Response{} = message, {run, rows} ->
          {run, tagged_copies(message) ++ rows}
      end)

    rows
  end

  defp part_entries(%Part.JobNotice{job_id: id}, _run, rows), do: [{:job, id} | rows]

  defp part_entries(%Part.ToolReturn{content: content}, run, rows) do
    case content do
      %{"job_id" => "job_" <> _ = id, "status" => status} when is_binary(status) ->
        if Record.text?(id), do: [{:job, id} | rows], else: rows

      text when is_binary(text) and is_binary(run) ->
        if id = OutputLimit.reference(text),
          do: [{:result, %{run_id: run, id: id}} | rows],
          else: rows

      _ ->
        rows
    end
  end

  defp part_entries(_, _, rows), do: rows

  defp tagged_copies(message), do: Enum.map(message_copies(message), &{:provider_copy, &1})

  defp message_copies(%Request{parts: parts}) do
    for %Part.User{content: content} <- parts,
        part <- FileReference.parts(content),
        {:ok, %{"provider" => provider, "file_id" => id}} <- [FileReference.normalize(part)],
        do: %{kind: :file, provider: provider, id: :binary.copy(id)}
  end

  # A response ID alone is not evidence it was stored. Adapter metadata must
  # explicitly confirm storage, including when it came from a foreign history.
  defp message_copies(%Response{
         continuation: %{
           "provider" => provider,
           "message_metadata" => %{"store" => true, "response_id" => id}
         }
       }) do
    case normalize_copy(%{kind: :response, provider: provider, id: id}) do
      {:ok, copy} -> [copy]
      {:error, _} -> []
    end
  end

  defp message_copies(%Response{}), do: []

  defp unique(rows), do: rows |> Enum.uniq() |> Enum.sort()
end
