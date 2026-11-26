defmodule ExAgent.Continuation.ToolRecovery do
  @moduledoc false

  alias ExAgent.{Retention, Tool}
  alias ExAgent.Continuation.{Frame, Outcome, Record, Retry, ToolEvidence}
  alias ExAgent.Message.Part.ToolReturn

  @statuses ~w(succeeded tool_error validation_error denied failed not_executed)a

  def binding(record, id) do
    with %{
           "kind" => "tool",
           "payload" => %{
             "phase" => "dispatch",
             "effect" => "write",
             "reconcile" => true,
             "idempotency_key" => key
           }
         } = intent <- record["execution"]["effects"][id]["intent"],
         true <- Retry.key?(key),
         {:ok, hash} <- Record.digest(intent) do
      {:ok, %{"effect_id" => id, "intent_hash" => hash}}
    else
      _ -> {:error, :invalid_reconciliation}
    end
  end

  defp current?(record, id) do
    execution = record["execution"]
    effect = execution["effects"][id]

    execution["state"] == "uncertain" and Retry.active_uncertain?(execution, id, effect) and
      current_call?(execution["progress"]["runtime"], id, effect["intent"])
  end

  defp current_call?(root, id, %{"call_id" => call, "payload" => payload}) do
    run = payload["run_id"]
    request = payload["model_request_id"]

    with %{"cursor" => "batch", "model_request_id" => ^request} = frame <- Frame.node(root, run),
         true <- frame["selected_tools"][payload["tool_name"]] === payload["schema_hash"] do
      if root["frame_version"] in [10, 11] do
        batch = root["tool_batches"][ToolEvidence.key(run, request)]

        root["children"][run]["status"] == "running" and
          match?(
            %{"state" => "dispatching", "source" => %{"id" => ^id}, "raw" => nil},
            batch["calls"][call]
          )
      else
        true
      end
    else
      _ -> false
    end
  end

  def lookup(record, id, %Tool{} = tool) do
    payload = record["execution"]["effects"][id]["intent"]["payload"]

    with true <- current?(record, id) or {:error, :invalid_transition},
         true <- matching_lookup?(tool, payload) or {:error, :tool_mismatch},
         {:ok, outcome} <- query(tool, payload["idempotency_key"]),
         {:ok, part, _} <- part(record, id, outcome),
         bytes = Outcome.encode(part),
         node = Frame.node(record["execution"]["progress"]["runtime"], payload["run_id"]),
         :ok <- Retention.check(bytes, node["tool_return_bytes"], :tool_return) do
      {:ok, bytes}
    end
  end

  defp matching_lookup?(tool, payload) do
    tool.name === payload["tool_name"] and is_function(tool.reconcile, 1) and
      Tool.validate_execution(tool) == :ok and
      Frame.fingerprint_matches?(tool, payload["schema_hash"])
  end

  defp query(tool, key) do
    result =
      Task.Supervisor.async_stream_nolink(
        ExAgent.TaskSupervisor,
        [key],
        tool.reconcile,
        max_concurrency: 1,
        timeout: tool.timeout || 5_000,
        on_timeout: :kill_task
      )
      |> Enum.to_list()

    case result do
      [{:ok, {:confirmed, outcome}}] ->
        {:ok, outcome}

      [{:ok, :not_executed}] ->
        {:ok, %{"status" => "not_executed", "data" => "The service confirmed non-execution."}}

      [{:ok, :unknown}] ->
        {:error, :execution_uncertain}

      [{:exit, _}] ->
        {:error, :execution_uncertain}

      _ ->
        {:error, :invalid_reconciliation}
    end
  catch
    _, _ -> {:error, :execution_uncertain}
  end

  def part(record, id, outcome) do
    intent = record["execution"]["effects"][id]["intent"]
    payload = intent["payload"]

    with %{"kind" => "tool", "call_id" => call} <- intent,
         true <- Record.outcome?(outcome),
         {:ok, value} <- Tool.JSON.normalize(outcome["data"]),
         status when not is_nil(status) <-
           Enum.find(@statuses, &(Atom.to_string(&1) == outcome["status"])),
         true <- matches_receipt?(payload, id, status, value) do
      part = %ToolReturn{
        tool_name: payload["tool_name"],
        tool_call_id: call,
        status: status,
        content: value
      }

      {:ok, check_schema(part, schema(record, payload)), %{outcome | "data" => value}}
    else
      _ -> {:error, :invalid_reconciliation}
    end
  end

  defp schema(%{"record_version" => 2} = record, payload) do
    data = Frame.request_data10(record, payload["run_id"], payload["model_request_id"])
    data["tool_descriptors"][payload["tool_name"]]["result_schema"]
  end

  defp schema(_, payload), do: payload["result_schema"]

  defp matches_receipt?(%{"reconcile_only" => true}, id, :succeeded, value),
    do: match?(%{"operation_id" => ^id}, value)

  defp matches_receipt?(_, _, _, _), do: true

  defp check_schema(%{status: :succeeded} = part, schema) when not is_nil(schema) do
    case Tool.validate_result(%Tool{result_schema: schema}, part.content) do
      {:ok, _} -> part
      {:error, _} -> %{part | status: :tool_error, content: Tool.Result.schema_error()}
    end
  end

  defp check_schema(part, _), do: part

  def checked_part(record, binding, bytes) do
    id = binding["effect_id"]
    intent = record["execution"]["effects"][id]["intent"]
    payload = intent["payload"]

    with {:ok, ^binding} <- binding(record, id),
         true <- current?(record, id) or {:error, :invalid_transition},
         {:ok, [%ExAgent.Message.Request{parts: [%ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(bytes),
         true <-
           part.status in @statuses and part.tool_name === payload["tool_name"] and
             part.tool_call_id === intent["call_id"] and part.usage == nil and
             Outcome.encode(part) === bytes,
         ^part <- check_schema(part, schema(record, payload)),
         node = Frame.node(record["execution"]["progress"]["runtime"], payload["run_id"]),
         :ok <- Retention.check(bytes, node["tool_return_bytes"], :tool_return) do
      {:ok, intent, part}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  end
end
