defmodule ExAgent.Continuation.Transition.Workflow do
  @moduledoc false

  import ExAgent.Continuation.Transition.Inbox, only: [pause_execution: 2, pause_fields: 2]

  import ExAgent.Continuation.Transition.Lifecycle,
    only: [expired?: 2, put_execution: 2, release: 2, worker: 4]

  import ExAgent.Continuation.Transition.WorkflowScope,
    only: [put_root10: 2, resources10: 3, root10: 1]

  import ExAgent.Continuation.Transition.WorkflowTools,
    only: [batch_key10: 1, call10: 2, observe10: 3, put_call10: 3]

  alias ExAgent.Message
  alias ExAgent.Continuation.{Approval, Budget, Frame, Record, Retry, ToolEvidence}
  alias ExAgent.Continuation.Transition.{Flow, WorkflowModel, WorkflowTools}

  # Narrow data-only operations. Callback results are trusted command inputs;
  # every mutation is assembled here and certified before Store saves anything.
  def reduce(r, operation, p, now) do
    root = r["execution"]["progress"]["runtime"]
    version = root["frame_version"]

    fields =
      case operation do
        op when op in ~w(flow_select_begin flow_merge_begin) and version == 11 ->
          []

        "flow_select" when version == 11 ->
          ~w(selected)

        "flow_merge" when version == 11 ->
          ~w(result elapsed_ms)

        "flow_branch_done" when version == 11 ->
          ~w(branch_id)

        "flow_host_failed" when version == 11 ->
          ~w(error marker elapsed_ms)

        "step_input" ->
          ~w(node_id node authority)

        "node_attach" ->
          ~w(run_id request_id call_id node_id node authority)

        "begin_effect" ->
          if(Map.has_key?(p, "call_id"),
            do: ~w(run_id request_id call_id),
            else: ~w(run_id request_id request_data)
          )

        "outcome" ->
          if(Map.has_key?(p, "call_id"),
            do:
              ~w(run_id request_id call_id result control) ++
                if(Map.has_key?(p, "usage"), do: ["usage"], else: []) ++
                if(Map.has_key?(p, "observation"), do: ["observation"], else: []),
            else: ~w(run_id request_id response model_data)
          )

        "batch_begin" ->
          ~w(run_id request_id)

        "call_prepared" ->
          ~w(run_id request_id call_id args)

        "call_reject" ->
          ~w(run_id request_id call_id reason error)

        "call_settle" ->
          ~w(run_id request_id call_id result control)

        op when op in ~w(call_prepare call_wait call_wrap) ->
          ~w(run_id request_id call_id)

        op when op in ~w(tool_resolution batch_consume) ->
          ~w(run_id request_id)

        "output_resolution" ->
          ~w(run_id request_id resolution)

        op when op in ~w(output_consume commentary_consume) ->
          ~w(run_id request_id)

        "node_fail" ->
          optional = if version == 10, do: ~w(admission elapsed_ms), else: ~w(admission)
          ~w(node_id) ++ Enum.filter(optional, &Map.has_key?(p, &1))

        op when op in ~w(node_suspend node_complete) ->
          ~w(node_id)

        "step_output" ->
          ~w(node_id elapsed_ms)

        "pause" ->
          pause_fields(p, ~w(elapsed_ms))

        "finish" ->
          ~w(elapsed_ms)

        "frontier_open" ->
          []

        _ ->
          nil
      end

    with {:fields, true} <- {:fields, is_list(fields)},
         :ok <- worker(r, p, ["epoch" | fields], now),
         false <- expired?(r["execution"], now),
         true <- p["epoch"] === root["frontier"]["epoch"],
         true <-
           version != 11 or
             operation not in ~w(begin_effect call_prepare call_prepared node_attach batch_begin) or
             not Map.has_key?(root["flow"]["failures"], Frame.branch_id11(root, p["run_id"])),
         true <-
           is_nil(root["frontier"]["fatal"]) or
             operation in ~w(outcome call_settle output_resolution finish flow_branch_done),
         true <- operation == "frontier_open" or root["frontier"]["state"] != "quiescent",
         {:ok, next} <- mutate10(r, operation, p, now) do
      next = if version == 11, do: close_call_fatal11(next), else: close_call_fatal10(next)

      # A sequence has a single step owner. Its drain and failure can commit in
      # this same CAS so that retrying a lost ACK yields the terminal record.
      if operation == "node_fail" and Map.has_key?(p, "elapsed_ms"),
        do: mutate10(next, "finish", p, now),
        else: {:ok, next}
    else
      {:fields, false} -> {:error, :unsupported_operation}
      {:error, _} = error -> error
      _ -> {:error, :invalid_frame10_transition}
    end
  rescue
    _ -> {:error, :invalid_frame10_transition}
  end

  defp close_call_fatal11(record) do
    root = root10(record)
    failures = ExAgent.Continuation.ToolEvidence.branch_fatals11(record)
    record = put_root10(record, put_in(root, ["flow", "failures"], failures))

    if root["binding"]["failure_policy"] == "fail_fast",
      do: close_call_fatal10(record),
      else: record
  end

  defp close_call_fatal10(record) do
    root = root10(record)

    case {root["cursor"], ExAgent.Continuation.ToolEvidence.selected_call_fatal10(record)} do
      {_, nil} ->
        record

      {cursor, fatal} when cursor != "failed" ->
        frontier = %{
          "epoch" =>
            root["frontier"]["epoch"] + if(root["frontier"]["state"] == "open", do: 1, else: 0),
          "state" => "draining",
          "reason" => "fatal",
          "fatal" => fatal
        }

        put_root10(record, Map.put(root, "frontier", frontier))

      _ ->
        record
    end
  end

  defp mutate10(r, operation, %{"call_id" => _} = p, now)
       when operation in ~w(begin_effect outcome),
       do: WorkflowTools.mutate10(r, operation, p, now)

  defp mutate10(r, operation, p, now) when operation in ~w(begin_effect outcome),
    do: WorkflowModel.mutate10(r, operation, p, now)

  defp mutate10(r, operation, p, now)
       when operation in ~w(batch_begin call_prepare call_prepared call_wait call_wrap call_settle call_reject tool_resolution batch_consume),
       do: WorkflowTools.mutate10(r, operation, p, now)

  defp mutate10(r, operation, p, now)
       when operation in ~w(flow_select_begin flow_select flow_branch_done flow_merge_begin flow_merge flow_host_failed),
       do: Flow.mutate10(r, operation, p, now)

  defp mutate10(r, "finish", p, now) do
    root = root10(r)
    true = Record.counter?(p["elapsed_ms"]) and Frame.call_fatal_closable10?(r)
    error = root["frontier"]["fatal"]["error"]

    children =
      Map.new(root["children"], fn {id, node} ->
        {id,
         if(node["status"] in ~w(completed failed),
           do: node,
           else: node |> Map.put("status", "cancelled") |> Map.put("error", error)
         )}
      end)

    batches =
      Map.new(root["tool_batches"], fn {id, batch} ->
        calls =
          Map.new(batch["calls"], fn {call_id, call} ->
            {call_id,
             if(call["state"] == "settled",
               do: call,
               else: call |> Map.put("state", "blocked") |> Map.put("blocked_by", "fatal")
             )}
          end)

        {id, Map.put(batch, "calls", calls)}
      end)

    root =
      root
      |> Map.put("children", children)
      |> Map.put("tool_batches", batches)
      |> Map.put("cursor", "failed")
      |> put_in(["frontier", "state"], "quiescent")

    root =
      if root["frame_version"] == 11, do: put_in(root, ["flow", "phase"], "failed"), else: root

    r = put_root10(r, root)

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "failed"))}
  end

  defp mutate10(r, operation, p, _now) when operation in ~w(step_input node_attach) do
    root = root10(r)
    node = p["node"]
    id = p["node_id"]
    true = Record.text?(id) and not Map.has_key?(root["children"], id)

    true =
      node["status"] == "running" and node["frame"]["run_step"] == 0 and
        node["frame"]["cursor"] == "request" and is_nil(node["frame"]["model_request_id"])

    true = node["frame"]["outcomes"] == %{}

    root =
      if operation == "step_input" do
        true =
          root["frontier"]["state"] == "open" and
            if(root["frame_version"] == 11,
              do:
                root["flow"]["phase"] == "running" and root["cursor"] == "running" and
                  node["link"]["step_id"] in root["flow"]["selected"],
              else: root["cursor"] in ~w(empty between_steps)
            )

        true = node["link"]["kind"] == "step" and node["parent_run_id"] == root["run_id"]
        Map.put(root, "cursor", "running")
      else
        call = call10(root, p)
        true = call["state"] == "prepared" and is_nil(call["source"])
        :ok = resources10(root, p["run_id"], :reserved)

        true =
          node["parent_run_id"] == p["run_id"] and
            node["link"] ===
              Map.merge(call["binding"], %{
                "kind" => "delegate",
                "parent_request_id" => p["request_id"],
                "call_id" => p["call_id"]
              })

        put_call10(root, p, %{
          call
          | "state" => "child",
            "source" => %{"kind" => "child", "id" => id}
        })
      end

    scope =
      put_in(root["scope"], ["nodes", id], %{
        "parent_run_id" => node["parent_run_id"],
        "requests" => 0,
        "tools" => 0
      })

    root = root |> put_in(["children", id], node) |> put_in(["authority", id], p["authority"])
    {:ok, put_root10(r, Frame.with_scope(root, scope))}
  end

  # Trusted producer attestations: validation/hook callbacks are not rerun by
  # transitions or Record.decode. Identity, phase, history and limits are checked
  # here and by the global certificate before the CAS can commit.
  defp mutate10(r, "output_resolution", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    request = p["request_id"]
    entry = p["resolution"]

    true = node["status"] == "running" and node["frame"]["cursor"] == "response"
    true = node["frame"]["model_request_id"] === request
    true = entry["run_id"] === p["run_id"] and entry["request_id"] === request
    true = is_nil(root["output_resolutions"][request])
    true = is_nil(root["tool_batches"][batch_key10(p)])
    {:ok, _} = ExAgent.Continuation.OutputResolution.output_config(entry)
    true = is_nil(entry["result_omitted"]) or node["link"]["kind"] == "step"

    veto = entry["decision"] == "veto" and root["frame_version"] == 11
    true = entry["decision"] in ~w(succeeded retry) or veto
    used = node["frame"]["output_retries_used"]
    limit = node["frame"]["limits"]["output_retries"]
    true = used <= limit
    exhausted = entry["decision"] == "retry" and used == limit
    true = is_nil(root["frontier"]["fatal"]) or exhausted or veto
    root = put_in(root, ["output_resolutions", request], entry)

    if exhausted do
      {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
      {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])

      node =
        node
        |> Map.put("status", "failed")
        |> Map.put("error", ExAgent.Continuation.OutputResolution.exhaustion_error10())
        |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))

      if node["link"]["kind"] == "delegate" do
        complete_delegate10(r, root, node, %{"node_id" => p["run_id"]})
      else
        {:ok, put_root10(r, put_in(root, ["children", p["run_id"]], node))}
      end
    else
      {:ok, put_root10(r, root)}
    end
  end

  defp mutate10(r, "output_consume", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    entry = root["output_resolutions"][p["request_id"]]
    true = node["status"] == "running" and node["frame"]["cursor"] == "response"
    true = node["frame"]["model_request_id"] === p["request_id"]
    true = entry["decision"] == "retry" and entry["run_id"] === p["run_id"]
    true = node["frame"]["output_retries_used"] < node["frame"]["limits"]["output_retries"]
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))
      |> put_in(["frame", "cursor"], "request")
      |> update_in(["frame", "output_retries_used"], &(&1 + 1))

    {:ok, put_root10(r, put_in(root, ["children", p["run_id"]], node))}
  end

  defp mutate10(r, "commentary_consume", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    frame = node["frame"]
    true = node["status"] == "running" and frame["cursor"] == "response"
    true = frame["model_request_id"] === p["request_id"]
    {:ok, messages} = Message.from_json(node["snapshot"]["message_history"])
    true = Frame.commentary_response10?(root, p["run_id"], p["request_id"], List.last(messages))

    root = put_in(root, ["children", p["run_id"], "frame", "cursor"], "request")
    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, operation, p, now) when operation in ~w(node_complete step_output) do
    root = root10(r)
    node = root["children"][p["node_id"]]

    true =
      node["status"] == "running" and
        node["link"]["kind"] == if(operation == "step_output", do: "step", else: "delegate") and
        node["frame"]["cursor"] == "response"

    if operation == "step_output" do
      true =
        Record.counter?(p["elapsed_ms"]) and
          (root["frontier"]["state"] == "open" or
             (root["frame_version"] == 11 and root["frontier"]["reason"] == "approval"))

      true = root["frame_version"] == 11 or Frame.active_step_id(root) == p["node_id"]
    end

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["parent_run_id"] != p["node_id"] or n["status"] == "completed"
      end)

    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    response = List.last(messages)

    entry = root["output_resolutions"][node["frame"]["model_request_id"]]

    {result, omitted, messages} =
      if is_nil(entry) do
        true = Message.Response.text_result?(response)

        {:ok, fingerprint} =
          Frame.output_fingerprint(%{
            output_mode: :text,
            allow_text_output: true,
            output_object: nil,
            output_tools: []
          })

        true = node["frame"]["output_fingerprint"] === fingerprint
        {ExAgent.Message.Response.text(response), nil, messages}
      else
        true = entry["decision"] == "succeeded"
        # A sequence may ACK a completed, unrepresentable typed value and report
        # its checkpoint omission. Delegated completion must still have raw data.
        true = operation == "step_output" or is_nil(entry["result_omitted"])
        {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])
        {entry["result"], entry["result_omitted"], messages ++ [message]}
      end

    node =
      node
      |> Map.put("status", "completed")
      |> Map.put("result", result)
      |> Map.put("result_omitted", omitted)
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages))
      |> put_in(["frame", "cursor"], "finish")

    node =
      case ExAgent.Continuation.ToolEvidence.child_retention_error10(root, node, result) do
        nil ->
          node

        error ->
          node
          |> Map.put("status", "failed")
          |> Map.put("result", nil)
          |> Map.put("result_omitted", nil)
          |> Map.put("error", error)
          |> put_in(["frame", "cursor"], "response")
      end

    if operation == "step_output" do
      terminal? =
        root["frame_version"] == 10 and
          node["link"]["index"] == length(root["binding"]["steps"]) - 1

      root =
        root
        |> put_in(["children", p["node_id"]], node)
        |> Map.put(
          "cursor",
          if(root["frame_version"] == 11,
            do: "running",
            else: if(terminal?, do: "completed", else: "between_steps")
          )
        )

      r = put_root10(r, root)

      if terminal? do
        true = not Record.unresolved?(r["execution"])

        progress =
          r["execution"]["progress"]
          |> Budget.refund(p["elapsed_ms"])
          |> Budget.confirm_refund(now)

        {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "completed"))}
      else
        {:ok, r}
      end
    else
      complete_delegate10(r, root, node, p)
    end
  end

  # A gated refusal is a trusted observation, like a host control. The
  # certificate independently checks the persisted position and effects.
  defp mutate10(r, "node_fail", p, _now) do
    root = root10(r)
    node = root["children"][p["node_id"]]
    true = node["status"] == "running" and node["link"]["kind"] == "step"

    error =
      case Map.fetch(p, "admission") do
        {:ok, cause} -> ToolEvidence.admission_error(cause)
        :error -> ToolEvidence.steps_error10(node["frame"]["limits"]["max_steps"])
      end

    node =
      node
      |> Map.put("status", "failed")
      |> Map.put("error", error)

    r = put_root10(r, put_in(root, ["children", p["node_id"]], node))
    true = ToolEvidence.terminal_admission10?(r, node)
    {:ok, r}
  end

  defp mutate10(r, "node_suspend", p, _now) do
    root = root10(r)
    execution = r["execution"]
    true = root["frontier"]["state"] == "draining" and root["frontier"]["reason"] == "approval"
    true = root["children"][p["node_id"]]["status"] == "running"

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["parent_run_id"] != p["node_id"] or n["status"] in ~w(suspended completed) or
          (root["frame_version"] == 11 and n["status"] in ~w(failed cancelled))
      end)

    true =
      Enum.all?(execution["effects"], fn {id, effect} ->
        effect["intent"]["payload"]["run_id"] != p["node_id"] or
          effect["state"] == "confirmed" or Retry.retired?(execution, id)
      end)

    true =
      Enum.all?(root["tool_batches"], fn {_, b} ->
        b["run_id"] != p["node_id"] or
          Enum.all?(b["calls"], fn {_, c} -> c["state"] in ~w(approval child settled) end)
      end)

    {:ok, put_root10(r, put_in(root, ["children", p["node_id"], "status"], "suspended"))}
  end

  defp mutate10(r, "pause", p, now) do
    root = root10(r)
    true = root["frontier"]["state"] == "draining" and root["frontier"]["reason"] == "approval"
    true = Record.counter?(p["elapsed_ms"])

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["status"] in ~w(suspended completed) or
          (root["frame_version"] == 11 and n["status"] in ~w(failed cancelled))
      end)

    true = not Record.unresolved?(r["execution"])

    approvals =
      for {_, b} <- root["tool_batches"],
          {id, c} <- b["calls"],
          c["state"] == "approval",
          into: %{} do
        child = root["children"][b["run_id"]]

        aid =
          "approval-" <> elem(Record.digest([b["run_id"], b["request_id"], "approval", id]), 1)

        {:ask, rule} = Frame.permission10(r, b["run_id"], b["request_id"], c["binding"])

        binding =
          c["binding"]
          |> Map.take(~w(tool_name args schema_hash))
          |> Map.merge(%{
            "id" => aid,
            "run_id" => b["run_id"],
            "call_id" => id,
            "definition" => child["definition"],
            "policy" => child["policy"],
            "requested_revision" => r["revision"] + 1
          })
          |> Approval.bind_rule(rule)

        {:ok, approval} = Approval.new(binding)

        {aid, approval}
      end

    true = map_size(approvals) > 0
    old = Map.get(r["execution"]["progress"], "approvals", %{})
    true = MapSet.disjoint?(MapSet.new(Map.keys(old)), MapSet.new(Map.keys(approvals)))
    root = put_in(root, ["frontier", "state"], "quiescent")
    r = put_root10(r, root)

    progress =
      r["execution"]["progress"]
      |> Map.put("approvals", Map.merge(old, approvals))
      |> Budget.refund(p["elapsed_ms"])
      |> Budget.confirm_refund(now)

    {:ok, pause_execution(put_in(r, ["execution", "progress"], progress), p)}
  end

  defp mutate10(r, "frontier_open", _p, _now) do
    root = root10(r)
    true = root["frontier"]["state"] == "quiescent"

    true =
      Enum.all?(r["execution"]["progress"]["approvals"], fn {_, a} -> Approval.decided?(a) end)

    root =
      root
      |> put_in(["frontier", "state"], "open")
      |> put_in(["frontier", "reason"], nil)
      |> update_in(["children"], fn children ->
        Map.new(children, fn {id, n} ->
          {id, if(n["status"] == "suspended", do: %{n | "status" => "running"}, else: n)}
        end)
      end)

    # Approvals do not themselves dispatch calls or authorize callback replay.
    {:ok, put_root10(r, root)}
  end

  defp mutate10(_, _, _, _), do: {:error, :unsupported_operation}

  defp complete_delegate10(r, root, node, p) do
    target = %{
      "run_id" => node["parent_run_id"],
      "request_id" => node["link"]["parent_request_id"],
      "call_id" => node["link"]["call_id"]
    }

    call = call10(root, target)
    true = call["state"] == "child" and is_nil(call["raw"])

    tool_call = %ExAgent.Message.Part.ToolCall{
      tool_name: node["link"]["tool_name"],
      tool_call_id: node["link"]["call_id"]
    }

    {:ok, raw} = ExAgent.Continuation.ToolEvidence.child_raw10(node, tool_call)

    root =
      root
      |> put_in(["children", p["node_id"]], node)
      |> put_call10(target, %{call | "raw" => raw})
      |> observe10(target, raw["result"])

    {:ok, put_root10(r, root)}
  end
end
