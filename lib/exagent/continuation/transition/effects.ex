defmodule ExAgent.Continuation.Transition.Effects do
  @moduledoc false

  import ExAgent.Continuation.Transition.Lifecycle,
    only: [expired?: 2, put_execution: 2, release: 2, settled: 2, worker: 4]

  import ExAgent.Continuation.Transition.WorkflowScope,
    only: [put_root10: 2, root10: 1, tool_contribution10: 4]

  import ExAgent.Continuation.Transition.WorkflowTools, only: [call10: 2, put_call10: 3]

  alias ExAgent.Continuation.{
    Budget,
    Frame,
    GuardrailEvidence,
    ModelRecovery,
    Outcome,
    Record,
    Retry,
    ToolEvidence,
    ToolRecovery
  }

  alias ExAgent.Continuation.Transition.{Checkpoints, Inbox, WorkflowTools}

  def reduce(r, "begin_effect", p, now) do
    extended? = Map.has_key?(p, "progress") or Map.has_key?(p, "snapshot")
    fields = if extended?, do: ~w(effect_id intent snapshot progress), else: ~w(effect_id intent)

    with :ok <- worker(r, p, fields, now),
         false <- expired?(r["execution"], now),
         true <- GuardrailEvidence.dispatch_allowed?(r["execution"]),
         true <- Record.text?(p["effect_id"]) and Record.intent?(p["intent"]),
         false <- Map.has_key?(r["execution"]["effects"], p["effect_id"]) do
      effect = %{"intent" => p["intent"], "state" => "running", "outcome" => nil}
      next = put_in(r, ["execution", "effects", p["effect_id"]], effect)

      if extended? do
        with true <-
               (p["intent"]["kind"] == "model" and
                  p["intent"]["payload"]["phase"] == "model_dispatch" and
                  is_map(p["intent"]["payload"]["request_data"])) or
                 (p["intent"]["kind"] == "tool" and
                    is_map(Retry.incoming(r["execution"], p["effect_id"]))),
             :ok <- Frame.validate(p["progress"]["runtime"]),
             next =
               next
               |> Map.put("snapshot", p["snapshot"])
               |> put_in(["execution", "progress"], Map.delete(p["progress"], "job_refusal")),
             :ok <- Frame.graph_evidence(next) do
          {:ok, next}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_model_intent}
        end
      else
        {:ok, next}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_effect}
    end
  end

  def reduce(r, "outcome", p, now) do
    with :ok <- worker(r, p, ~w(effect_id outcome snapshot progress), now),
         :ok <- effect_running(r, p["effect_id"]),
         true <- Record.outcome?(p["outcome"]) and is_map(p["progress"]) do
      {:ok, Checkpoints.save_outcome(r, p)}
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  def reduce(r, "resolve_call", p, now) do
    with :ok <- worker(r, p, ~w(effect_id intent outcome snapshot progress), now),
         true <- Record.text?(p["effect_id"]) and Record.intent?(p["intent"]),
         true <-
           p["intent"]["kind"] == "tool" and p["intent"]["payload"]["phase"] == "pre_dispatch",
         false <- Map.has_key?(r["execution"]["effects"], p["effect_id"]),
         true <- Record.outcome?(p["outcome"]) and Outcome.valid?(p["outcome"]["data"]),
         true <- p["outcome"]["status"] in ~w(validation_error denied not_executed unknown),
         true <-
           p["outcome"]["data"]["phase"] == "final" and
             p["outcome"]["data"]["raw_hash"] === p["outcome"]["data"]["result_hash"] and
             is_map(p["progress"]),
         true <-
           GuardrailEvidence.reject_call?(p["outcome"], p["intent"], p["progress"]["runtime"]) do
      effect = %{"intent" => p["intent"], "state" => "confirmed", "outcome" => p["outcome"]}
      r = put_in(r, ["execution", "effects", p["effect_id"]], effect)
      {:ok, Checkpoints.save_outcome(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_resolution}
    end
  end

  def reduce(r, "finalize_call", p, now) do
    previous = get_in(r, ["execution", "effects", p["effect_id"], "outcome"])

    with :ok <- worker(r, p, ~w(effect_id outcome snapshot progress), now),
         %{"state" => "confirmed", "intent" => %{"kind" => "tool"} = intent} <-
           r["execution"]["effects"][p["effect_id"]],
         true <-
           Record.outcome?(p["outcome"]) and
             (Outcome.valid?(previous["data"]) or Outcome.supplied?(previous["data"])) and
             Outcome.valid?(p["outcome"]["data"]),
         true <- previous["data"]["phase"] == "raw" and p["outcome"]["data"]["phase"] == "final",
         true <- p["outcome"]["data"]["raw_hash"] === previous["data"]["raw_hash"],
         true <- is_map(p["progress"]),
         runtime = p["progress"]["runtime"],
         frame = Frame.node(runtime, intent["payload"]["run_id"] || runtime["run_id"]),
         part = Frame.outcome_evidence(frame, intent["call_id"]),
         true <- Outcome.final_status?(previous["status"], p["outcome"]["status"], part),
         true <- GuardrailEvidence.finalize?(previous, p["outcome"], part) do
      {:ok, Checkpoints.save_outcome(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_finalization}
    end
  end

  def reduce(r, "tool_interrupted", p, now) do
    execution = r["execution"]
    effect = execution["effects"][p["effect_id"]]

    with :ok <- worker(r, p, ~w(effect_id), now),
         %{"state" => "running", "intent" => %{"kind" => "tool", "payload" => payload}} <- effect,
         true <- payload["phase"] == "dispatch" and ToolEvidence.effect_class(payload) == :write,
         false <- Retry.retired?(execution, p["effect_id"]) do
      execution = put_in(execution["progress"], Budget.abandon(execution["progress"]))
      {:ok, put_execution(r, release(execution, "uncertain"))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_effect}
    end
  end

  # The command binds the normalized proposal and its projected result. The
  # Store derives the frame at commit so the command stays stable on replay.
  def reduce(r, "reconcile", %{"proposal_hash" => hash} = p, now) do
    e = r["execution"]
    outcome = p["outcome"]

    with true <-
           Record.exact?(p, ~w(effect_id outcome result proposal_hash)) and Outcome.hash?(hash),
         true <- e["state"] == "uncertain" or {:error, :invalid_transition},
         :ok <- effect_unresolved(r, p["effect_id"]),
         %{"intent" => %{"kind" => "tool", "call_id" => call_id, "payload" => intent}} <-
           e["effects"][p["effect_id"]],
         true <- Record.outcome?(outcome) and outcome["status"] not in ~w(unknown deferred),
         {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(p["result"]),
         true <- part.tool_call_id === call_id and part.tool_name === intent["tool_name"],
         true <- Outcome.new(part, GuardrailEvidence.reconciled_phase(e)) == {:ok, outcome},
         runtime = e["progress"]["runtime"],
         run_id = Map.get(intent, "run_id", runtime["run_id"]),
         runtime = Frame.put_outcome(runtime, run_id, part),
         :ok <- Frame.validate(runtime) do
      save_reconciliation(
        r,
        %{
          "effect_id" => p["effect_id"],
          "outcome" => outcome,
          "snapshot" => r["snapshot"],
          "progress" => Map.put(e["progress"], "runtime", runtime)
        },
        now
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_command}
    end
  end

  # Legacy Store commands include the computed frame and snapshot.
  def reduce(r, "reconcile", p, now) do
    cond do
      not Record.exact?(p, ~w(effect_id outcome snapshot progress)) ->
        {:error, :invalid_command}

      r["execution"]["state"] != "uncertain" ->
        {:error, :invalid_transition}

      not Record.outcome?(p["outcome"]) or p["outcome"]["status"] == "unknown" or
          not is_map(p["progress"]) ->
        {:error, :invalid_command}

      true ->
        with :ok <- effect_unresolved(r, p["effect_id"]) do
          save_reconciliation(r, p, now)
        end
    end
  end

  def reduce(r, "reconcile_model", p, now) do
    with true <- Record.exact?(p, ~w(effect_id outcome snapshot progress)),
         true <- r["execution"]["state"] in ~w(uncertain ready),
         false <- Retry.retired?(r["execution"], p["effect_id"]),
         %{"intent" => %{"kind" => "model", "payload" => intent}} = effect <-
           r["execution"]["effects"][p["effect_id"]],
         true <-
           effect["state"] == "running" or effect["outcome"]["status"] == "unknown" or
             effect["outcome"]["data"]["state_available"] === false,
         true <-
           Record.outcome?(p["outcome"]) and p["outcome"]["status"] == "succeeded" and
             Outcome.model_valid?(p["outcome"]["data"]) and
             p["outcome"]["data"]["state_available"],
         :ok <- Frame.validate(p["progress"]["runtime"]),
         frame = Frame.node(p["progress"]["runtime"], intent["run_id"]),
         true <-
           frame["cursor"] == "response" and
             frame["model_request_id"] == effect["intent"]["call_id"],
         true <-
           Record.digest(frame["model_data"]) == {:ok, p["outcome"]["data"]["model_state_hash"]} do
      next = Checkpoints.save_outcome(r, p)
      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  end

  def reconcile_tool(r, %{"deferred_hash" => hash} = p, now) do
    with true <- Record.exact?(p, ~w(binding result deferred_hash)) and Outcome.hash?(hash),
         {:ok, _intent, part} <- ToolRecovery.checked_part(r, p["binding"], p["result"], hash),
         {:ok, outcome} <- Outcome.supplied(part, hash) do
      supplied = %{
        "effect_id" => p["binding"]["effect_id"],
        "deferred_hash" => hash,
        "outcome" => outcome,
        "result" => p["result"]
      }

      Inbox.supply_result(
        r,
        supplied,
        now,
        ~w(succeeded tool_error failed denied not_executed),
        :reconcile
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  end

  def reconcile_tool(r, p, now) do
    with true <- Record.exact?(p, ~w(binding result)),
         id = p["binding"]["effect_id"],
         {:ok, intent, part} <- ToolRecovery.checked_part(r, p["binding"], p["result"], nil) do
      target = %{
        "run_id" => intent["payload"]["run_id"],
        "request_id" => intent["payload"]["model_request_id"],
        "call_id" => intent["call_id"]
      }

      if root10(r)["frame_version"] in [10, 11] do
        payload =
          Map.merge(target, %{
            "result" => p["result"],
            "control" => %{"retry" => false, "error" => nil}
          })

        payload =
          if part.status == :not_executed,
            do: payload,
            else:
              Map.put(
                payload,
                "usage",
                ExAgent.Message.Usage.to_map(ExAgent.Message.Usage.qualify(nil))
              )

        with {:ok, next} <- WorkflowTools.mutate10(r, "outcome", payload, now) do
          {:ok, put_in(next, ["execution", "state"], settled(next, now))}
        end
      else
        with {:ok, r} <- reconcile_tool_usage3(r, target, id, part.status) do
          phase = GuardrailEvidence.reconciled_phase(r["execution"])
          {:ok, outcome} = Outcome.new(part, phase)
          {:ok, hash} = Outcome.hash(p["result"])

          reduce(
            r,
            "reconcile",
            %{
              "effect_id" => id,
              "outcome" => outcome,
              "result" => p["result"],
              "proposal_hash" => hash
            },
            now
          )
        end
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_reconciliation}
  end

  defp reconcile_tool_usage3(r, _, _, :not_executed), do: {:ok, r}

  defp reconcile_tool_usage3(r, target, id, _) do
    root = root10(r)
    run = target["run_id"]
    operation = tool_contribution10(root, target, id, ExAgent.Message.Usage.qualify(nil))

    if Enum.any?(
         root["scope"]["operations"],
         &(&1["run_id"] == run and &1["id"] == operation["id"])
       ) do
      {:ok, r}
    else
      scope = update_in(root["scope"], ["operations"], &(&1 ++ [operation]))
      root = Frame.with_scope(root, scope)
      progress = r["execution"]["progress"]

      with {:ok, snapshot, runtime} <- ModelRecovery.refresh_usage(r["snapshot"], root, progress) do
        {:ok,
         r
         |> Map.put("snapshot", snapshot)
         |> put_in(["execution", "progress", "runtime"], runtime)}
      end
    end
  end

  # A run a cancel or expire closed takes evidence, never a new attempt.
  def retry_effect(r, payload, actor, now, operation_id) do
    with false <- expired?(r["execution"], now),
         nil <- Record.closing(r),
         {:ok, execution} <- Retry.authorize(r, payload, actor, now, operation_id) do
      next = %{r | "execution" => execution}

      next =
        if payload["accept_duplicate_risk"], do: next, else: prepare_read_retry(next, payload)

      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      true -> {:error, :expired}
      state when is_binary(state) -> {:error, :invalid_transition}
      {:error, _} = error -> error
    end
  end

  defp prepare_read_retry(r, %{"binding" => binding, "request_id" => request}) do
    run = binding["node_id"]
    root = root10(r)
    call = r["execution"]["effects"][binding["effect_id"]]["intent"]["call_id"]

    if root["frame_version"] in [10, 11] do
      target = %{"run_id" => run, "request_id" => request, "call_id" => call}
      current = call10(root, target)
      put_root10(r, put_call10(root, target, %{current | "state" => "prepared", "source" => nil}))
    else
      node = Frame.node(root, run)
      node = update_in(node["outcomes"], &Map.delete(&1, call))
      put_in(r, ["execution", "progress", "runtime"], Frame.put_node(root, run, node))
    end
  end

  defp effect_running(r, id) do
    case r["execution"]["effects"][id] do
      %{"state" => "running"} -> :ok
      _ -> {:error, :invalid_effect}
    end
  end

  defp effect_unresolved(r, id) do
    execution = r["execution"]

    if Retry.active_uncertain?(execution, id, execution["effects"][id]),
      do: :ok,
      else: {:error, :invalid_effect}
  end

  defp save_reconciliation(r, p, now) do
    r = Checkpoints.save_outcome(r, p)
    {:ok, put_in(r, ["execution", "state"], settled(r, now))}
  end
end
