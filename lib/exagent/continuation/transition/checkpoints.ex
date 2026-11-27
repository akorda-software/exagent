defmodule ExAgent.Continuation.Transition.Checkpoints do
  @moduledoc false

  import ExAgent.Continuation.Transition.Lifecycle,
    only: [expired?: 2, no_running: 1, open?: 1, put_execution: 2, release: 2, worker: 4]

  alias ExAgent.Continuation.{Frame, HandoffJournal, Outcome, Record}

  def reduce(r, "checkpoint", p, now) do
    with :ok <- worker(r, p, ~w(snapshot progress), now),
         :ok <- no_running(r),
         true <- is_map(p["progress"]) do
      {:ok,
       r |> Map.put("snapshot", p["snapshot"]) |> put_in(["execution", "progress"], p["progress"])}
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  def reduce(r, "handoff", p, now) do
    fields = ~w(frame snapshot target call_id view)
    fields = if is_map(p["input_guardrail"]), do: ["input_guardrail" | fields], else: fields

    with :ok <- worker(r, p, fields, now),
         :ok <- no_running(r),
         false <- open?(r["execution"]) or expired?(r["execution"], now) do
      HandoffJournal.consume(
        r,
        p["frame"],
        p["snapshot"],
        p["target"],
        p["call_id"],
        p["view"],
        p["input_guardrail"]
      )
    else
      true -> {:error, :invalid_continuation_handoff}
      {:error, _} = error -> error
    end
  end

  def reduce(r, "node_checkpoint", p, now) do
    old = r["execution"]["progress"]

    with :ok <- worker(r, p, ~w(node_id snapshot progress), now),
         true <- p["snapshot"] === r["snapshot"],
         true <- Map.delete(old, "runtime") === Map.delete(p["progress"], "runtime"),
         :ok <- Frame.node_transition(old["runtime"], p["progress"]["runtime"], p["node_id"]),
         false <-
           Enum.any?(r["execution"]["effects"], fn {_, effect} ->
             effect["state"] == "running" and
               effect["intent"]["payload"]["run_id"] == p["node_id"]
           end),
         next = put_in(r, ["execution", "progress"], p["progress"]),
         :ok <- Frame.validate_child_binding(next, p["node_id"]) do
      {:ok, next}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_node_checkpoint}
    end
  end

  def reduce(r, "delegation_outcome", p, now) do
    progress = r["execution"]["progress"]
    old = progress["runtime"]
    child = get_in(old, ["children", p["node_id"]])

    with :ok <- worker(r, p, ~w(node_id snapshot progress), now),
         %{"status" => "completed", "call" => call} <- child,
         true <- p["snapshot"] === r["snapshot"],
         true <- Map.delete(progress, "runtime") === Map.delete(p["progress"], "runtime"),
         current = p["progress"]["runtime"],
         outcome = current["children"][p["node_id"]]["outcome"],
         true <- Record.outcome?(outcome) and Outcome.valid?(outcome["data"]),
         parent = Frame.node(current, child["parent_run_id"]),
         %ExAgent.Message.Part.ToolReturn{} = part <- Frame.outcome(parent, call["call_id"]),
         true <-
           Outcome.final_status?("succeeded", Atom.to_string(part.status), part) and
             part.tool_name == call["tool_name"],
         true <- Outcome.hash(part) == {:ok, outcome["data"]["result_hash"]},
         true <- delegation_phase?(child, outcome, part),
         expected =
           old
           |> Frame.put_node(
             child["parent_run_id"],
             Frame.put_outcome(Frame.node(old, child["parent_run_id"]), part)
           )
           |> put_in(["children", p["node_id"], "outcome"], outcome)
           |> put_in(["children", p["node_id"], "parent_result"], Outcome.encode(part)),
         true <- current === expected do
      {:ok, put_in(r, ["execution", "progress"], p["progress"])}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_delegation_outcome}
    end
  end

  defp delegation_phase?(
         %{"outcome" => nil} = child,
         %{"status" => "succeeded", "data" => %{"phase" => "raw"} = data},
         part
       ) do
    raw = %{part | content: child["result"], usage: nil, payload_omitted: nil}
    Outcome.hash(raw) == {:ok, data["raw_hash"]} and data["raw_hash"] === data["result_hash"]
  end

  defp delegation_phase?(
         %{"outcome" => %{"status" => "succeeded", "data" => %{"phase" => "raw"} = old}},
         %{"status" => status, "data" => %{"phase" => "final"} = data},
         part
       ),
       do:
         old["raw_hash"] === data["raw_hash"] and Outcome.final_status?("succeeded", status, part)

  defp delegation_phase?(_, _, _), do: false

  def save_outcome(r, p) do
    r =
      r |> Map.put("snapshot", p["snapshot"]) |> put_in(["execution", "progress"], p["progress"])

    r =
      r
      |> put_in(["execution", "effects", p["effect_id"], "state"], "confirmed")
      |> put_in(["execution", "effects", p["effect_id"], "outcome"], p["outcome"])

    if p["outcome"]["status"] == "unknown",
      do: put_execution(r, release(r["execution"], "uncertain")),
      else: r
  end
end
