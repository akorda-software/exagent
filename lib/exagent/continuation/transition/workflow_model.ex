defmodule ExAgent.Continuation.Transition.WorkflowModel do
  @moduledoc false

  import ExAgent.Continuation.Transition.Lifecycle, only: [settled: 2]

  import ExAgent.Continuation.Transition.WorkflowScope,
    only: [
      ancestors10: 2,
      contribution10: 3,
      count10: 4,
      put_root10: 2,
      resources10: 3,
      root10: 1
    ]

  alias ExAgent.Continuation.{Frame, ModelRecovery, Outcome, Record, Retry}

  def mutate10(r, "begin_effect", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]

    true =
      (root["frontier"]["state"] == "open" or
         (root["frame_version"] == 11 and root["frontier"]["reason"] == "approval")) and
        node["status"] == "running"

    true =
      root["frame_version"] != 11 or
        not Map.has_key?(root["flow"]["failures"], Frame.branch_id11(root, p["run_id"]))

    true = node["frame"]["cursor"] == "request" and node["frame"]["outcomes"] == %{}
    true = ExAgent.Continuation.RequestData.valid10?(p["request_data"])
    :ok = resources10(root, p["run_id"], :request)

    true =
      Record.digest(node["frame"]["model_data"]) == {:ok, p["request_data"]["model_state_hash"]}

    true =
      Enum.all?(r["execution"]["effects"], fn {_, e} ->
        e["intent"]["call_id"] != p["request_id"]
      end)

    step = node["frame"]["run_step"] + 1
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    true = ExAgent.Retention.executable?(messages)

    payload = %{
      "run_id" => p["run_id"],
      "phase" => "model_dispatch",
      "step" => step,
      "history_index" => length(messages),
      "request_data" => p["request_data"]
    }

    payload =
      case Retry.model_plan(r["execution"], node["frame"]) do
        nil ->
          payload

        %{"plan" => plan, "data" => data} ->
          true = p["request_id"] === plan["new_request_id"] and p["request_data"] === data

          Map.merge(payload, %{
            "retry_of" => plan["original_effect_id"],
            "idempotency_key" => plan["idempotency_key"]
          })
      end

    intent = %{
      "kind" => "model",
      "call_id" => p["request_id"],
      "payload" => payload
    }

    id =
      "model-" <> elem(Record.digest([p["run_id"], p["request_id"], "model", p["request_id"]]), 1)

    ancestors = ancestors10(root["scope"], p["run_id"])

    op = %{
      "id" => ["model", p["request_id"]],
      "run_id" => p["run_id"],
      "usage" => nil,
      "terminal_usage" => nil,
      "complete" => false,
      "ancestors" => Map.new(ancestors, &{&1, nil})
    }

    scope =
      root["scope"]
      |> update_in(["operations"], &(&1 ++ [op]))
      |> count10(ancestors, "requests", 1)

    node =
      node
      |> put_in(["frame", "run_step"], step)
      |> put_in(["snapshot", "revision"], step)
      |> put_in(["frame", "model_request_id"], p["request_id"])
      # The attached input precedes request preparation. Bind the effective
      # request in the same CAS as its intent, not a pre-preparation inventory or
      # an attempt-local timeout. The certificate also checks every prior request,
      # so this cannot silently replace a previously confirmed binding.
      |> put_in(["frame", "selected_tools"], p["request_data"]["tools"])
      |> put_in(["frame", "settings"], p["request_data"]["settings"])
      |> put_in(["frame", "output_fingerprint"], p["request_data"]["output_fingerprint"])

    root = root |> put_in(["children", p["run_id"]], node) |> Frame.with_scope(scope)

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", id], %{
       "intent" => intent,
       "state" => "running",
       "outcome" => nil
     })}
  end

  def mutate10(r, "outcome", p, _now) do
    {id, _effect} =
      Enum.find(r["execution"]["effects"], fn {_, e} ->
        e["intent"]["kind"] == "model" and e["intent"]["call_id"] == p["request_id"] and
          e["intent"]["payload"]["run_id"] == p["run_id"]
      end)

    {:ok, [%ExAgent.Message.Response{} = response]} = ExAgent.Message.from_json(p["response"])
    {:ok, confirm_workflow_model(r, id, response, p["model_data"])}
  end

  # The Store and the authorized model preflight derive the same candidate
  # from the saved intent. The command carries no host-computed tree or usage.
  @doc false
  def reconcile_workflow_model(r, p, now) do
    e = r["execution"]

    with true <- Record.exact?(p, ~w(effect_id response model_data)),
         true <- e["state"] == "uncertain" or {:error, :invalid_transition},
         false <- Retry.retired?(e, p["effect_id"]),
         %{"state" => "running", "intent" => %{"kind" => "model"}} <-
           e["effects"][p["effect_id"]],
         {:ok, [%ExAgent.Message.Response{} = response]} <-
           ExAgent.Message.from_json(p["response"]),
         {:ok, _} <- ModelRecovery.response_json(response) do
      next = confirm_workflow_model(r, p["effect_id"], response, p["model_data"])
      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      {:error, :invalid_transition} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_model_reconciliation}
  end

  defp confirm_workflow_model(r, id, response, model_data) do
    root = root10(r)
    effect = r["execution"]["effects"][id]
    %{"kind" => "model", "call_id" => request, "payload" => %{"run_id" => run}} = effect["intent"]
    node = root["children"][run]

    true = effect["state"] == "running" and node["status"] == "running"
    true = node["frame"]["cursor"] == "request" and node["frame"]["model_request_id"] == request
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    true = length(messages) == effect["intent"]["payload"]["history_index"]

    slot =
      case node["frame"]["limits"] do
        %{"max_history_bytes" => history_limit, "max_payload_bytes" => payload_limit} ->
          {:ok, slot} =
            ExAgent.Retention.durable_slots(messages, response, run, history_limit, payload_limit)

          slot

        _ ->
          node["frame"]["tool_return_bytes"]
      end

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [response]))
      |> put_in(["frame", "model_data"], model_data)
      |> put_in(["frame", "cursor"], "response")
      |> put_in(["frame", "tool_return_bytes"], slot)

    scope =
      update_in(root["scope"], ["operations"], fn ops ->
        Enum.map(ops, fn op ->
          if op["id"] == ["model", request] and op["run_id"] == run,
            do: contribution10(op, response.usage, true),
            else: op
        end)
      end)

    r
    |> put_root10(root |> put_in(["children", run], node) |> Map.put("scope", scope))
    |> put_in(["execution", "effects", id], %{
      effect
      | "state" => "confirmed",
        "outcome" => Outcome.model(response, model_data)
    })
  end
end
