defmodule ExAgent.Continuation.ModelRecovery do
  @moduledoc false
  alias ExAgent.{Continuation, Message, Model, Retention}
  alias ExAgent.Continuation.{Frame, Outcome, Retry, ScopeLedger, Transition}
  alias ExAgent.Message.Usage
  require Model

  def payload(%{"record_version" => 2} = record, effect_id, evidence) do
    with false <- Retry.retired?(record["execution"], effect_id),
         %{"intent" => %{"kind" => "model"}} <- record["execution"]["effects"][effect_id],
         %{} <- evidence,
         true <- Enum.sort(Map.keys(evidence)) == [:model_data, :response],
         {:ok, json} <- response_json(evidence[:response]),
         {:ok, model_data} <- ExAgent.Tool.JSON.normalize(evidence[:model_data]) do
      {:ok, %{"effect_id" => effect_id, "response" => json, "model_data" => model_data}}
    else
      {:error, {:incomplete_response, _}} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  end

  def payload(record, effect_id, evidence) do
    effect = record["execution"]["effects"][effect_id]
    runtime = record["execution"]["progress"]["runtime"]

    with %{"intent" => %{"kind" => "model", "call_id" => request, "payload" => intent}} <- effect,
         false <- Retry.retired?(record["execution"], effect_id),
         true <- intent["phase"] == "model_dispatch",
         :ok <- Frame.validate(runtime),
         %{} = frame <- Frame.node(runtime, intent["run_id"]),
         true <- frame["model_request_id"] == request and frame["run_step"] === intent["step"],
         true <-
           is_map(evidence) and
             Enum.sort(Map.keys(evidence)) in [
               [:model_data, :response],
               [:accounting, :model_data, :response]
             ],
         {:ok, json} <- response_json(evidence[:response]),
         {:ok, [%Message.Response{} = response]} <- Message.from_json(json),
         {:ok, model_data} <- ExAgent.Tool.JSON.normalize(evidence[:model_data]),
         {:ok, scope} <-
           ScopeLedger.reconcile_request(
             runtime["scope"],
             intent["run_id"],
             request,
             response.usage,
             evidence[:accounting]
           ),
         saved = node_snapshot(record, intent["run_id"]),
         {:ok, messages} <- Message.from_json(saved["message_history"]),
         true <- length(messages) in [intent["history_index"], intent["history_index"] + 1],
         prefix = Enum.take(messages, intent["history_index"]),
         true <- length(prefix) == intent["history_index"] do
      frame = frame |> Map.put("cursor", "response") |> Map.put("model_data", model_data)
      runtime = Frame.put_node(runtime, intent["run_id"], frame) |> Frame.with_scope(scope)
      saved = Map.put(saved, "message_history", Message.to_json(prefix ++ [response]))
      {snapshot, runtime} = put_snapshot(record, runtime, intent["run_id"], saved)
      {:ok, snapshot, runtime} = refresh_usage(snapshot, runtime, record["execution"]["progress"])
      progress = Map.put(record["execution"]["progress"], "runtime", runtime)

      {:ok,
       %{
         "effect_id" => effect_id,
         "outcome" => Outcome.model(response, model_data),
         "snapshot" => snapshot,
         "progress" => progress
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_model_reconciliation}
  end

  def response_json(%Message.Response{} = response) do
    with :ok <- completed(response.finish_reason),
         :ok <- Message.Response.validate_tool_call_ids(response),
         true <- Retention.executable?([response]),
         {:ok, json} <- Message.checkpoint_response_json(response) do
      {:ok, json}
    else
      {:error, {:incomplete_response, _}} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  end

  def response_json(_), do: {:error, :invalid_model_reconciliation}

  defp completed(finish) when Model.complete_finish?(finish), do: :ok
  defp completed(finish), do: {:error, {:incomplete_response, Model.normalize_finish(finish)}}

  def validate(%{"record_version" => 2} = record, payload, opts, store) do
    cond do
      record["record_id"] !== opts[:record_id] ->
        {:error, :record_mismatch}

      # The Store verifies the entire command digest and returns the receipt
      # before checking the current revision. A replay needs no model codec.
      Map.has_key?(record["receipts"], opts[:operation_id]) ->
        :ok

      record["revision"] !== opts[:revision] ->
        {:error, :conflict}

      true ->
        run = record["execution"]["effects"][payload["effect_id"]]["intent"]["payload"]["run_id"]

        with {:ok, agent, config} <-
               Continuation.effect_binding(record, payload["effect_id"], opts, store),
             {:ok, candidate} <-
               Transition.reconcile_workflow_model(
                 record,
                 payload,
                 System.system_time(:millisecond)
               ) do
          ExAgent.Run.Restore.validate_workflow_model_reconciliation(
            agent,
            candidate,
            config,
            run
          )
        end
    end
  end

  def validate(record, payload, opts, store) do
    effect_id = payload["effect_id"]
    run_id = record["execution"]["effects"][effect_id]["intent"]["payload"]["run_id"]

    candidate =
      record
      |> Map.put("snapshot", payload["snapshot"])
      |> put_in(["execution", "progress"], payload["progress"])
      |> put_in(["execution", "effects", effect_id, "state"], "confirmed")
      |> put_in(["execution", "effects", effect_id, "outcome"], payload["outcome"])
      |> put_in(["execution", "state"], "ready")

    target =
      if run_id == payload["progress"]["runtime"]["run_id"],
        do: candidate,
        else: Frame.child_record(candidate, run_id)

    with {:ok, agent, config} <- Continuation.effect_binding(record, effect_id, opts, store),
         do: ExAgent.validate_model_reconciliation(agent, target, config)
  rescue
    _ -> {:error, :invalid_model_reconciliation}
  end

  defp node_snapshot(record, id) do
    runtime = record["execution"]["progress"]["runtime"]
    if id == runtime["run_id"], do: record["snapshot"], else: runtime["children"][id]["snapshot"]
  end

  defp put_snapshot(record, runtime, id, snapshot) do
    if id == runtime["run_id"],
      do: {snapshot, runtime},
      else: {record["snapshot"], put_in(runtime, ["children", id, "snapshot"], snapshot)}
  end

  def refresh_usage(snapshot, runtime, progress) do
    with {:ok, usage} <- ScopeLedger.usage(runtime["scope"], runtime["run_id"]) do
      usage =
        if progress["conversation_usage"],
          do: Usage.add(Usage.from_map!(progress["conversation_usage"]), usage),
          else: usage

      :ok = Retention.usage_error(usage)
      snapshot = Map.put(snapshot, "usage", Usage.to_map(usage))

      runtime =
        if Map.has_key?(runtime, "children") do
          children =
            Map.new(runtime["children"], fn {id, child} ->
              {:ok, usage} = ScopeLedger.usage(runtime["scope"], id)
              {id, put_in(child, ["snapshot", "usage"], Usage.to_map(usage))}
            end)

          Map.put(runtime, "children", children)
        else
          runtime
        end

      {:ok, snapshot, runtime}
    end
  end
end
