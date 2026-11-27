defmodule ExAgent.Continuation.Frame.WorkflowEvidence do
  @moduledoc false

  alias ExAgent.{Message, Model}

  alias ExAgent.Continuation.{
    Frame,
    OutputResolution,
    PlanProjection,
    Record,
    Retry,
    ToolEvidence
  }

  alias ExAgent.Continuation.Frame.{Approvals, Tree, Workflow}
  require Model

  # The caller has checked the frame grammar. A matching snapshot from the
  # previous checked record supplies its decoded history, but every link to
  # the current graph, journal and ledger is still checked below.
  def certify(
        %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => version} = root}}} =
          record,
        previous,
        histories
      )
      when version in [10, 11] do
    e = record["execution"]

    with true <-
           if(version == 11,
             do: call_fatal_frontier11?(record),
             else: call_fatal_frontier10?(record)
           ),
         true <- root["cursor"] in ~w(empty running between_steps completed failed),
         true <- root["cursor"] == "completed" == (e["state"] == "completed"),
         true <- root["cursor"] == "failed" == (e["state"] == "failed"),
         true <- if(version == 11, do: failed_closure11?(record), else: failed_closure10?(record)),
         true <- successful_closure10?(record),
         true <- OutputResolution.coverage?(record),
         true <-
           root["frontier"]["state"] != "quiescent" or
             (not Record.unresolved?(e) and
                Enum.all?(root["tool_batches"], fn {_, b} ->
                  Enum.all?(b["calls"], fn {_, c} ->
                    c["state"] in ~w(approval child settled blocked)
                  end)
                end)),
         true <-
           e["state"] in ~w(claimed completed cancelled expired) or
             recovered_flow_drain11?(e) or
             (e["state"] in ~w(ready uncertain) and root["frontier"]["state"] == "open") or
             (e["state"] == "ready" and root["cursor"] == "empty") or
             root["frontier"]["state"] == "quiescent",
         :ok <- Tree.graph_evidence(record),
         true <- ToolEvidence.evidence?(record),
         true <- Approvals.approvals10?(record),
         {:ok, histories} <- certify_nodes(record, root, previous, histories) do
      {:ok, histories}
    else
      _ -> {:error, :invalid_step_evidence}
    end
  rescue
    _ -> {:error, :invalid_step_evidence}
  end

  def certify(_, _, _), do: {:error, :invalid_step_evidence}

  def certify(record) do
    with :ok <- Frame.validate(record["execution"]["progress"]["runtime"]),
         {:ok, _} <- certify(record, nil, %{}) do
      :ok
    else
      _ -> {:error, :invalid_step_evidence}
    end
  end

  defp certify_nodes(record, root, previous, histories) do
    [namespace, "agent", id] = record["key"]
    key = {namespace, :agent, id}

    Enum.reduce_while(root["children"], {:ok, %{}}, fn {id, child}, {:ok, checked} ->
      with {:ok, messages} <- child_history(id, child["snapshot"], previous, histories, key),
           true <- child["status"] in ~w(running suspended completed failed cancelled),
           true <- node_evidence10?(record, id, child, messages) do
        {:cont, {:ok, Map.put(checked, id, messages)}}
      else
        _ -> {:halt, {:error, :invalid_step_evidence}}
      end
    end)
  end

  defp child_history(id, snapshot, previous, histories, key) do
    case histories do
      %{^id => messages} ->
        if snapshot === previous["children"][id]["snapshot"],
          do: {:ok, messages},
          else: read_child_history(snapshot, key)

      _ ->
        read_child_history(snapshot, key)
    end
  end

  defp read_child_history(snapshot, key) do
    with {:ok, {_, messages}} <- Record.snapshot_with_history(snapshot, key), do: {:ok, messages}
  end

  defp call_fatal_frontier11?(record) do
    root = record["execution"]["progress"]["runtime"]

    root["flow"]["failures"] === ToolEvidence.branch_fatals11(record) and
      if Workflow.host_failure11?(root) do
        record["execution"]["state"] == "failed" and root["frontier"]["state"] == "quiescent"
      else
        if root["binding"]["failure_policy"] == "fail_fast" and root["flow"]["failures"] != %{} do
          call_fatal_frontier10?(record)
        else
          is_nil(root["frontier"]["fatal"]) and root["frontier"]["reason"] != "fatal"
        end
      end
  end

  @doc false
  def host_closable11?(record) do
    execution = record["execution"]
    root = execution["progress"]["runtime"]

    root["frame_version"] == 11 and
      not Enum.any?(execution["effects"], fn {id, effect} ->
        Retry.active_uncertain?(execution, id, effect)
      end) and
      Enum.all?(root["tool_batches"], fn {_, b} ->
        Enum.all?(b["calls"], fn {_, c} -> c["state"] in ~w(settled blocked) end)
      end)
  end

  defp failed_closure11?(record) do
    root = record["execution"]["progress"]["runtime"]

    Enum.all?(root["children"], fn {id, n} ->
      n["status"] not in ~w(failed cancelled) or branch_failure11?(root, id, n) or
        (record["execution"]["state"] == "failed" and n["status"] == "cancelled" and
           n["error"] === root["frontier"]["fatal"]["error"])
    end) and
      Enum.all?(root["tool_batches"], fn {_, b} ->
        Enum.all?(b["calls"], fn {_, c} ->
          c["state"] != "blocked" or
            Map.has_key?(root["flow"]["failures"], Workflow.branch_id11(root, b["run_id"])) or
            record["execution"]["state"] == "failed"
        end)
      end) and
      (record["execution"]["state"] != "failed" or call_fatal_closable10?(record) or
         (Workflow.host_failure11?(root) and host_closable11?(record)))
  end

  defp branch_failure11?(root, id, node) do
    fatal = root["flow"]["failures"][Workflow.branch_id11(root, id)]
    is_map(fatal) and Workflow.fatal10?(fatal, root) and node["error"] === fatal["error"]
  end

  @doc false
  def branch_closable11?(record, branch) do
    root = record["execution"]["progress"]["runtime"]
    fatal = root["flow"]["failures"][branch]

    is_map(fatal) and Workflow.fatal10?(fatal, root) and branch_drained?(record, branch)
  end

  @doc false
  def branch_drained?(record, branch) do
    execution = record["execution"]
    root = execution["progress"]["runtime"]

    root["frame_version"] in [10, 11] and
      not Enum.any?(execution["effects"], fn {id, effect} ->
        Workflow.branch_id11(root, effect["intent"]["payload"]["run_id"]) == branch and
          Retry.active_uncertain?(execution, id, effect)
      end) and
      Enum.all?(root["tool_batches"], fn {_, b} ->
        Workflow.branch_id11(root, b["run_id"]) != branch or
          Enum.all?(b["calls"], fn {_, c} ->
            c["state"] not in ~w(preparing wrapping) and
              (c["state"] != "dispatching" or not is_nil(c["raw"]))
          end)
      end)
  end

  defp call_fatal_frontier10?(record) do
    root = record["execution"]["progress"]["runtime"]

    case ToolEvidence.selected_call_fatal10(record) do
      nil ->
        is_nil(root["frontier"]["fatal"]) and root["frontier"]["reason"] != "fatal"

      fatal ->
        root["frontier"]["fatal"] === fatal and root["frontier"]["reason"] == "fatal" and
          ({root["frontier"]["state"], record["execution"]["state"]} in [
             {"draining", "claimed"},
             {"draining", "cancelled"},
             {"draining", "expired"},
             {"quiescent", "failed"}
           ] or recovered_flow_drain11?(record["execution"])) and
          Enum.all?(root["tool_batches"], fn {_, batch} ->
            Enum.all?(batch["calls"], fn {_, call} ->
              is_nil(call["control"]["error"]) or call["control"]["retry"] === true or
                (is_nil(batch["resolution"]) and is_nil(batch["consumption"]) and
                   root["children"][batch["run_id"]]["frame"]["model_request_id"] ==
                     batch["request_id"])
            end)
          end)
    end
  end

  @doc false
  def recovered_flow_drain11?(e) do
    root = e["progress"]["runtime"]

    reason =
      case root["frontier"]["reason"] do
        "fatal" ->
          root["binding"]["failure_policy"] == "fail_fast" and root["flow"]["failures"] != %{}

        "approval" ->
          is_nil(root["frontier"]["fatal"]) and
            Enum.any?(root["tool_batches"], fn {_, b} ->
              Enum.any?(b["calls"], fn {_, c} -> c["state"] == "approval" end)
            end)

        _ ->
          false
      end

    root["frame_version"] == 11 and e["state"] in ~w(ready uncertain) and
      root["flow"]["phase"] == "running" and root["frontier"]["state"] == "draining" and reason and
      e["state"] == "uncertain" == Record.unresolved?(e)
  end

  # Trusted CAS inputs certify persisted phases, not a live worker/PID drain.
  @doc false
  def call_fatal_closable10?(record) do
    execution = record["execution"]
    root = execution["progress"]["runtime"]

    root["frame_version"] in [10, 11] and root["frontier"]["reason"] == "fatal" and
      is_map(ToolEvidence.selected_call_fatal10(record)) and
      not Enum.any?(execution["effects"], fn {id, effect} ->
        Retry.active_uncertain?(execution, id, effect)
      end) and
      Enum.all?(root["tool_batches"], fn {_, batch} ->
        Enum.all?(batch["calls"], fn {_, call} ->
          call["state"] not in ~w(preparing wrapping) and
            (call["state"] != "dispatching" or not is_nil(call["raw"]))
        end)
      end)
  end

  defp failed_closure10?(record) do
    root = record["execution"]["progress"]["runtime"]

    if record["execution"]["state"] == "failed" do
      call_fatal_closable10?(record) and
        Enum.all?(root["children"], fn {_, node} ->
          node["status"] == "completed" or OutputResolution.terminal_exhaustion10?(record, node) or
            ToolEvidence.terminal_retention10?(record, node) or
            ToolEvidence.terminal_admission10?(record, node) or
            (node["status"] == "cancelled" and
               node["error"] === root["frontier"]["fatal"]["error"])
        end) and
        Enum.all?(root["tool_batches"], fn {_, batch} ->
          Enum.all?(batch["calls"], fn {_, call} -> call["state"] in ~w(settled blocked) end)
        end) and
        is_nil(record["execution"]["progress"]["active_budget"]["reserved_ms"]) and
        is_nil(record["execution"]["progress"]["active_budget"]["refund_at"])
    else
      Enum.all?(root["children"], fn {_, node} -> node["status"] != "cancelled" end) and
        Enum.all?(root["tool_batches"], fn {_, batch} ->
          Enum.all?(batch["calls"], fn {_, call} -> call["state"] != "blocked" end)
        end)
    end
  end

  defp successful_closure10?(record) do
    root = record["execution"]["progress"]["runtime"]

    Enum.all?(root["tool_batches"], fn {_, batch} ->
      root["children"][batch["run_id"]]["status"] != "completed" or
        (is_map(batch["consumption"]) and is_map(batch["resolution"]) and
           is_nil(batch["resolution"]["error"]) and
           Enum.all?(batch["calls"], fn {_, call} -> call["state"] == "settled" end))
    end) and
      (root["cursor"] != "completed" or
         (root["frontier"]["state"] == "open" and not Record.unresolved?(record["execution"]) and
            is_nil(record["execution"]["progress"]["active_budget"]["reserved_ms"]) and
            is_nil(record["execution"]["progress"]["active_budget"]["refund_at"])))
  end

  defp node_evidence10?(record, id, child, messages) do
    execution = record["execution"]
    root = execution["progress"]["runtime"]
    frame = child["frame"]

    true =
      Record.positive?(frame["tool_return_bytes"]) and
        frame["tool_return_bytes"] <= Record.max_bytes()

    [%Message.Request{run_id: ^id, parts: first_parts} | _] = messages
    # init_state/3 preserves the template's system instructions in this first
    # canonical request. Only that prefix may precede the single bound input.
    [%Message.Part.User{content: input}] =
      Enum.drop_while(first_parts, &match?(%Message.Part.System{}, &1))

    models =
      record["execution"]["effects"]
      |> Map.values()
      |> Enum.filter(
        &(&1["intent"]["kind"] == "model" and &1["intent"]["payload"]["run_id"] == id)
      )
      |> Enum.sort_by(& &1["intent"]["payload"]["step"])

    expected_input =
      case child["link"]["kind"] do
        "step" ->
          child["link"]["input"]

        "delegate" ->
          data =
            Tree.request_data10(
              record,
              child["parent_run_id"],
              child["link"]["parent_request_id"]
            )

          descriptor = data["tool_descriptors"][child["link"]["tool_name"]]["delegation"]
          true = is_map(descriptor)
          true = Enum.all?(~w(definition policy model_ref), &(descriptor[&1] === child[&1]))
          child["link"]["args"][descriptor["prompt_arg"]]
      end

    true =
      input === expected_input and
        (child["link"]["kind"] == "step" or is_binary(expected_input))

    true =
      frame["first_new_message_index"] === 0 and
        child["snapshot"]["revision"] === frame["run_step"]

    true = authority_node10?(root, id)

    confirmed = Enum.filter(models, &(&1["state"] == "confirmed"))
    true = OutputResolution.evidence?(record, child, messages, confirmed)
    true = PlanProjection.verify_node?(models, record["execution"], id, messages)

    true =
      Enum.with_index(models)
      |> Enum.all?(fn {model, index} ->
        p = model["intent"]["payload"]

        op =
          Enum.find(
            root["scope"]["operations"],
            &(&1["run_id"] == id and &1["id"] == ["model", model["intent"]["call_id"]])
          )

        model_accounting10?(op, model, Enum.at(messages, p["history_index"])) and
          if index == 0 do
            is_nil(p["retry_of"]) and p["history_index"] === 1
          else
            follows_model10?(p, Enum.at(models, index - 1), id, root, messages)
          end
      end)

    true = child["snapshot"]["usage"] === Tree.usage10(root["scope"], id)

    true =
      Enum.all?(models, fn model ->
        p = model["intent"]["payload"]
        data = p["request_data"]

        retry_fields =
          if is_binary(p["retry_of"]) and
               Retry.plans(execution)[p["retry_of"]]["new_request_id"] ===
                 model["intent"]["call_id"],
             do: ~w(retry_of idempotency_key),
             else: []

        Record.exact?(p, ~w(phase run_id step history_index request_data) ++ retry_fields) and
          ExAgent.Continuation.RequestData.valid10?(data) and
          data["model_ref"] === child["model_ref"] and
          ExAgent.Retention.executable?(Enum.take(messages, p["history_index"])) and
          data["tools"] === frame["selected_tools"] and data["settings"] === frame["settings"] and
          data["output_fingerprint"] === frame["output_fingerprint"] and
          model["state"] in ~w(running confirmed) and
          (model["state"] == "running" or
             (model["outcome"]["status"] == "succeeded" and
                model["outcome"]["data"]["state_available"] === true))
      end)

    true =
      Enum.all?(root["tool_batches"], fn {_, batch} ->
        batch["run_id"] != id or Approvals.batch_bindings10?(record, batch)
      end)

    case List.last(models) do
      nil ->
        length(messages) == 1 and frame["cursor"] == "request" and frame["outcomes"] == %{} and
          (child["status"] in ~w(running suspended cancelled) or
             ToolEvidence.terminal_admission10?(record, child))

      model ->
        p = model["intent"]["payload"]
        confirmed = model["state"] == "confirmed"

        hash =
          if confirmed,
            do: model["outcome"]["data"]["model_state_hash"],
            else: p["request_data"]["model_state_hash"]

        true = Record.digest(frame["model_data"]) == {:ok, hash}
        batch = root["tool_batches"][ToolEvidence.key(id, model["intent"]["call_id"])]
        output = root["output_resolutions"][model["intent"]["call_id"]]
        index = p["history_index"]
        response = Enum.at(messages, index)

        commentary? =
          confirmed and commentary_response10?(root, id, model["intent"]["call_id"], response)

        cond do
          not confirmed ->
            status = child["status"]

            (status == "running" or
               (not is_nil(Retry.model_plan(execution, frame)) and
                  (status == "cancelled" or
                     (status == "failed" and branch_failure11?(root, id, child))))) and
              frame["cursor"] == "request" and p["history_index"] == length(messages) and
              is_nil(batch)

          child["status"] == "failed" ->
            terminal =
              (is_nil(batch) and
                 ((OutputResolution.terminal_exhaustion10?(record, child) and
                     length(messages) == p["history_index"] + 2) or
                    ToolEvidence.terminal_retention10?(record, child))) or
                (ToolEvidence.terminal_admission10?(record, child) and
                   length(messages) == index + if(commentary?, do: 1, else: 2))

            branch =
              root["frame_version"] == 11 and branch_failure11?(root, id, child) and
                ((frame["cursor"] == "batch" and is_map(batch) and
                    length(messages) == p["history_index"] + 1) or
                   (frame["cursor"] == "response" and is_nil(batch) and
                      length(messages) in [p["history_index"] + 1, p["history_index"] + 2]))

            terminal or branch

          child["status"] == "completed" ->
            frame["cursor"] == "finish" and is_nil(batch) and
              if is_nil(output) do
                length(messages) == index + 1 and
                  Message.Response.text_result?(response) and
                  child["result"] === Message.Response.text(response)
              else
                output["decision"] == "succeeded" and
                  length(messages) == p["history_index"] + 2
              end

          not is_nil(batch["consumption"]) ->
            frame["cursor"] == "request" and child["status"] in ~w(running suspended cancelled) and
              length(messages) == p["history_index"] + 2

          output["decision"] == "retry" and frame["cursor"] == "request" ->
            child["status"] in ~w(running suspended cancelled) and
              length(messages) == p["history_index"] + 2

          commentary? and frame["cursor"] == "request" ->
            child["status"] in ~w(running suspended cancelled) and length(messages) == index + 1

          not is_nil(batch) ->
            frame["cursor"] == "batch" and child["status"] in ~w(running suspended cancelled) and
              length(messages) == p["history_index"] + 1

          true ->
            frame["cursor"] == "response" and child["status"] in ~w(running suspended cancelled) and
              length(messages) == p["history_index"] + 1
        end
    end
  end

  defp follows_model10?(
         %{"retry_of" => original},
         %{"state" => "running", "intent" => prior},
         id,
         _root,
         _messages
       ) do
    request = prior["call_id"]
    original == Tree.journal_id(id, request, "model", request)
  end

  defp follows_model10?(p, previous, id, root, messages) do
    prior = previous["intent"]
    request = prior["call_id"]
    index = prior["payload"]["history_index"]
    batch = root["tool_batches"][ToolEvidence.key(id, request)]
    output = root["output_resolutions"][request]

    next =
      cond do
        not is_nil(batch["consumption"]) or output["decision"] == "retry" -> index + 2
        commentary_response10?(root, id, request, Enum.at(messages, index)) -> index + 1
        true -> nil
      end

    previous["state"] == "confirmed" and
      p["history_index"] === next and
      p["request_data"]["model_state_hash"] === previous["outcome"]["data"]["model_state_hash"]
  end

  @doc false
  def commentary_response10?(
        root,
        run,
        request,
        %Message.Response{finish_reason: finish} = response
      )
      when Model.complete_finish?(finish) do
    is_nil(root["tool_batches"][ToolEvidence.key(run, request)]) and
      is_nil(root["output_resolutions"][request]) and Message.Response.commentary_only?(response)
  end

  def commentary_response10?(_, _, _, _), do: false

  defp model_accounting10?(op, model, response) do
    usage = if model["state"] == "confirmed", do: response.usage
    data = if is_nil(usage), do: nil, else: Message.Usage.to_map(usage)

    complete =
      model["state"] == "confirmed" and
        (is_nil(usage) or Message.Usage.complete?(usage))

    is_map(op) and op["usage"] === data and op["terminal_usage"] === data and
      op["complete"] === complete and
      Enum.all?(op["ancestors"], fn {_, value} -> value === data end)
  end

  defp authority_node10?(root, id) do
    child = root["children"][id]
    parent = root["authority"][child["parent_run_id"]]
    own = root["authority"][id]

    parent_usage =
      if child["parent_run_id"] == root["run_id"],
        do: parent["usage"],
        else: root["children"][child["parent_run_id"]]["frame"]["limits"]["usage"]

    Enum.all?(parent["policies"], &(&1 in own["policies"])) and
      bounded10?(own["deadline_at"], parent["deadline_at"]) and
      bounded10?(own["max_concurrent_requests"], parent["max_concurrent_requests"]) and
      Enum.all?(parent_usage, fn {key, value} ->
        current = child["frame"]["limits"]["usage"][key]

        if key == "accounting",
          do: value != "strict" or current == "strict",
          else: bounded10?(current, value)
      end)
  end

  defp bounded10?(_, nil), do: true
  defp bounded10?(nil, _), do: false
  defp bounded10?(current, original), do: current <= original
end
