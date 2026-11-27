defmodule ExAgent.Continuation.ToolRecovery do
  @moduledoc false

  alias ExAgent.{Retention, Tool}
  alias ExAgent.Continuation.{Deferral, Frame, Outcome, Record, Retry, ToolEvidence}
  alias ExAgent.Message.Part.ToolReturn

  @statuses ~w(succeeded tool_error validation_error denied failed not_executed)a
  @deferred_statuses @statuses -- [:validation_error]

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
      %{
        "kind" => "tool",
        "payload" => %{"phase" => "dispatch", "effect" => "write", "reconcile" => false}
      } ->
        {:error, :no_reconciler}

      _ ->
        {:error, :invalid_reconciliation}
    end
  end

  defp current?(record, id) do
    execution = record["execution"]
    effect = execution["effects"][id]

    execution["state"] == "uncertain" and Retry.active_uncertain?(execution, id, effect) and
      current_call?(execution["progress"]["runtime"], id, effect["intent"])
  end

  defp current_deferral?(record, id, hash) do
    execution = record["execution"]
    effect = execution["effects"][id]
    deferred = effect["outcome"]["data"]

    record["record_version"] == 1 and
      {execution["state"], effect["outcome"]["status"]} in [
        {"pending", "deferred"},
        {"uncertain", "unknown"}
      ] and
      Deferral.deferred?(effect) and deferred["kind"] == "external" and
      not Retry.retired?(execution, id) and Deferral.hash(effect) == {:ok, hash} and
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

    with {:ok, args, deferred_hash} <- lookup_args(record, id, tool.reconcile),
         true <- matching_lookup?(tool, payload) or {:error, :tool_mismatch},
         {:ok, outcome} <- query(tool, args),
         {:ok, part} <- lookup_part(record, id, tool, outcome, deferred_hash),
         bytes = Outcome.encode(part),
         node = Frame.node(record["execution"]["progress"]["runtime"], payload["run_id"]),
         :ok <- Retention.check(bytes, node["tool_return_bytes"], :tool_return) do
      evidence = %{"result" => bytes}

      {:ok,
       if(deferred_hash, do: Map.put(evidence, "deferred_hash", deferred_hash), else: evidence)}
    end
  end

  defp matching_lookup?(tool, payload) do
    tool.name === payload["tool_name"] and is_function(tool.reconcile) and
      Tool.validate_execution(tool) == :ok and
      Frame.fingerprint_matches?(tool, payload["schema_hash"])
  end

  defp lookup_args(record, id, reconcile) do
    effect = record["execution"]["effects"][id]
    key = effect["intent"]["payload"]["idempotency_key"]

    if is_function(reconcile, 2) do
      with true <- Deferral.deferred?(effect),
           {:ok, hash} <- Deferral.hash(effect),
           true <- current_deferral?(record, id, hash) do
        {:ok, [key, effect["outcome"]["data"]["meta"]], hash}
      else
        _ ->
          if current?(record, id),
            do: {:error, :execution_uncertain},
            else: {:error, :invalid_transition}
      end
    else
      if current?(record, id), do: {:ok, [key], nil}, else: {:error, :invalid_transition}
    end
  end

  defp query(tool, args) do
    result =
      Task.Supervisor.async_stream_nolink(
        ExAgent.TaskSupervisor,
        [args],
        &apply(tool.reconcile, &1),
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

  defp lookup_part(record, id, _tool, outcome, nil) do
    with {:ok, part, _} <- part(record, id, outcome), do: {:ok, part}
  end

  defp lookup_part(record, id, tool, outcome, _deferred_hash) do
    intent = record["execution"]["effects"][id]["intent"]

    with true <- Record.exact?(outcome, ~w(status data)),
         status when not is_nil(status) <-
           Enum.find(@deferred_statuses, &(Atom.to_string(&1) == outcome["status"])),
         {:ok, value} <- deferred_content(tool, status, outcome["data"]) do
      {:ok,
       %ToolReturn{
         tool_name: tool.name,
         tool_call_id: intent["call_id"],
         status: status,
         content: value
       }}
    else
      _ -> {:error, :invalid_reconciliation}
    end
  end

  defp deferred_content(tool, :succeeded, %Tool.Content{} = value),
    do: Tool.validate_result_payload(tool, value)

  defp deferred_content(%Tool{result_schema: schema}, :succeeded, value) when not is_nil(schema),
    do: Tool.JSON.result_data(value)

  defp deferred_content(_, :tool_error, value) when not is_binary(value),
    do: {:error, :invalid_reconciliation}

  defp deferred_content(_, _, value), do: Tool.JSON.normalize(value)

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
    case Tool.validate_result(%Tool{name: part.tool_name, result_schema: schema}, part.content) do
      {:ok, _} -> part
      {:error, _} -> %{part | status: :tool_error, content: Tool.Result.schema_error()}
    end
  end

  defp check_schema(part, _), do: part

  def checked_part(record, binding, bytes, deferred_hash) do
    id = binding["effect_id"]
    intent = record["execution"]["effects"][id]["intent"]
    payload = intent["payload"]

    with {:ok, ^binding} <- binding(record, id),
         true <- active_lookup?(record, id, deferred_hash) or {:error, :invalid_transition},
         {:ok, [%ExAgent.Message.Request{parts: [%ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(bytes),
         true <-
           part.status in @statuses and part.tool_name === payload["tool_name"] and
             part.tool_call_id === intent["call_id"] and part.usage == nil and
             Outcome.encode(part) === bytes,
         true <- checked_result?(record, payload, part, deferred_hash),
         node = Frame.node(record["execution"]["progress"]["runtime"], payload["run_id"]),
         :ok <- Retention.check(bytes, node["tool_return_bytes"], :tool_return) do
      {:ok, intent, part}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  end

  defp active_lookup?(record, id, nil), do: current?(record, id)
  defp active_lookup?(record, id, hash), do: current_deferral?(record, id, hash)

  defp checked_result?(record, payload, part, nil),
    do: check_schema(part, schema(record, payload)) === part

  defp checked_result?(_, _, part, _deferred_hash), do: part.status in @deferred_statuses
end
