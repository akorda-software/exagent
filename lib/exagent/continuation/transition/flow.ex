defmodule ExAgent.Continuation.Transition.Flow do
  @moduledoc false

  import ExAgent.Continuation.Transition.Lifecycle, only: [put_execution: 2, release: 2]
  import ExAgent.Continuation.Transition.WorkflowScope, only: [put_root10: 2, root10: 1]

  alias ExAgent.Continuation.{Budget, Frame, Record}
  alias ExAgent.Tool.JSON

  def mutate10(r, "flow_select_begin", _p, _now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "idle" and
        root["frontier"]["state"] == "open"

    {:ok, put_root10(r, put_in(root, ["flow", "phase"], "selecting"))}
  end

  def mutate10(r, "flow_select", p, _now) do
    root = root10(r)
    true = root["frame_version"] == 11 and root["flow"]["phase"] == "selecting"
    ids = Enum.map(root["binding"]["steps"], & &1["id"])
    selected = p["selected"]

    true =
      is_list(selected) and selected != [] and selected === Enum.filter(ids, &(&1 in selected))

    true =
      (root["binding"]["kind"] == "parallel" and selected === ids) or
        (root["binding"]["kind"] == "router" and length(selected) == 1)

    root =
      root
      |> put_in(["flow", "phase"], "running")
      |> put_in(["flow", "selected"], selected)
      |> Map.put("cursor", "running")

    {:ok, put_root10(r, root)}
  end

  def mutate10(r, "flow_branch_done", p, _now) do
    root = root10(r)
    true = root["frame_version"] == 11 and Frame.branch_closable11?(r, p["branch_id"])
    fatal = root["flow"]["failures"][p["branch_id"]]

    ids =
      root["children"]
      |> Enum.filter(fn {id, _} -> Frame.branch_id11(root, id) == p["branch_id"] end)
      |> Enum.map(&elem(&1, 0))

    children =
      Map.new(root["children"], fn {id, n} ->
        {id,
         if id in ids and n["status"] not in ~w(completed failed) do
           n
           |> Map.put("status", if(n["link"]["kind"] == "step", do: "failed", else: "cancelled"))
           |> Map.put("error", fatal["error"])
           |> append_veto_returns11(root, id, fatal)
         else
           n
         end}
      end)

    batches =
      Map.new(root["tool_batches"], fn {id, b} ->
        calls =
          if b["run_id"] in ids,
            do:
              Map.new(b["calls"], fn {cid, c} ->
                {cid,
                 if(c["state"] == "settled",
                   do: c,
                   else: c |> Map.put("state", "blocked") |> Map.put("blocked_by", "fatal")
                 )}
              end),
            else: b["calls"]

        {id, Map.put(b, "calls", calls)}
      end)

    root = root |> Map.put("children", children) |> Map.put("tool_batches", batches)
    {:ok, put_root10(r, root)}
  end

  def mutate10(r, "flow_merge_begin", _p, _now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "running" and
        Frame.terminal_branches11?(root)

    true = root["frontier"]["state"] == "open" and not Record.unresolved?(r["execution"])
    true = root["binding"]["failure_policy"] == "collect" or root["flow"]["failures"] == %{}
    {:ok, put_root10(r, put_in(root, ["flow", "phase"], "merging"))}
  end

  def mutate10(r, "flow_merge", p, now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "merging" and
        Frame.terminal_branches11?(root)

    true = Record.counter?(p["elapsed_ms"])
    {:ok, result} = JSON.normalize(p["result"])

    true =
      result === p["result"] and
        byte_size(Jason.encode!(result)) <= root["binding"]["max_result_bytes"]

    root =
      root
      |> put_in(["flow", "phase"], "completed")
      |> put_in(["flow", "result"], result)
      |> Map.put("cursor", "completed")

    r = put_root10(r, root)
    true = not Record.unresolved?(r["execution"])

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "completed"))}
  end

  def mutate10(r, "flow_host_failed", p, now) do
    root = root10(r)
    true = root["frame_version"] == 11 and root["flow"]["phase"] in ~w(selecting merging)
    true = Record.counter?(p["elapsed_ms"]) and Frame.host_closable11?(r)
    true = not is_nil(p["error"]) and ExAgent.Continuation.ToolEvidence.error?(p["error"])
    true = ExAgent.Retention.marker!(p["marker"]) === p["marker"]
    true = p["error"]["omitted"] === p["marker"]

    true =
      is_nil(p["marker"]) or
        (root["flow"]["phase"] == "merging" and p["marker"]["boundary"] == "output" and
           p["marker"]["limit"] === root["binding"]["max_result_bytes"] and
           p["marker"]["bytes"] > p["marker"]["limit"])

    phase = root["flow"]["phase"]

    root =
      root
      |> put_in(["flow", "phase"], "failed")
      |> put_in(["flow", "host_error"], %{"phase" => phase, "error" => p["error"]})
      |> put_in(["flow", "result_omitted"], p["marker"])
      |> Map.put("cursor", "failed")
      |> Map.put("frontier", %{
        "epoch" => root["frontier"]["epoch"] + 1,
        "state" => "quiescent",
        "reason" => "fatal",
        "fatal" => %{"kind" => "root", "error" => p["error"]}
      })

    r = put_root10(r, root)

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "failed"))}
  end

  defp append_veto_returns11(node, root, id, %{"kind" => "output", "run_id" => id} = fatal) do
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])

    {:ok, [message]} =
      ExAgent.Message.from_json(root["output_resolutions"][fatal["request_id"]]["parts"])

    put_in(node, ["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))
  end

  defp append_veto_returns11(node, _, _, _), do: node
end
