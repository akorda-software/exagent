defmodule ExAgent.Continuation.Transition.Inbox do
  @moduledoc false

  import ExAgent.Continuation.Transition.Lifecycle,
    only: [
      expired?: 2,
      no_running: 1,
      open?: 1,
      put_execution: 2,
      release: 2,
      settled: 2,
      worker: 4
    ]

  alias ExAgent.Continuation.{
    Approval,
    Budget,
    Deferral,
    Frame,
    Outcome,
    OutcomeReservation,
    Record,
    Retry
  }

  alias ExAgent.Continuation.Transition.Checkpoints
  alias ExAgent.Observability.OpenTelemetry

  # A batch pauses for new approvals, open deferrals or both.
  def reduce(r, "pause", p, now) do
    deferred? = Deferral.count(r["execution"]) > 0

    with :ok <- worker(r, p, pause_fields(p, ~w(snapshot progress)), now),
         :ok <- no_running(r),
         false <- expired?(r["execution"], now),
         true <- is_map(p["progress"]),
         true <-
           if(Map.has_key?(p["progress"], "approvals"),
             do:
               Approval.collection?(p["progress"]["approvals"]) and
                 valid_pause_approvals?(r, p["progress"]["approvals"], deferred?),
             else: deferred? and not Map.has_key?(r["execution"]["progress"], "approvals")
           ) do
      r =
        r
        |> Map.put("snapshot", p["snapshot"])
        |> put_in(["execution", "progress"], Budget.confirm_refund(p["progress"], now))

      {:ok, pause_execution(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_pause}
    end
  end

  # A host-supplied result for a deferral: data only, bound to the deferred
  # outcome by hash. The payload carries only the deferral and its result, so a
  # retry replays whatever else the inbox decided since; the reducer puts the
  # return in the frame. A pending run is ready once nothing else is open; a
  # deferral a cancellation or expiry left unconfirmed resolves its uncertainty
  # and the run keeps that close.
  def reduce(r, "supply_result", p, now) do
    supply_result(r, p, now, ~w(succeeded failed denied not_executed))
  end

  def reduce(r, "wake_timer", %{"effect_id" => id, "deferred_hash" => hash} = p, now) do
    with true <- map_size(p) == 2 and Record.text?(id) and Outcome.hash?(hash),
         {:ok, payload, _, _} <-
           Deferral.supplied_payload(r, id, hash, :not_executed, "The deferred timer elapsed.") do
      supply_result(r, payload, now, ~w(not_executed), :timer)
    else
      _ -> {:error, :invalid_command}
    end
  end

  def reduce(_, "wake_timer", _, _), do: {:error, :invalid_transition}

  def supply_input(r, command, now) do
    e = r["execution"]

    with true <- e["state"] == "pending" or {:error, :invalid_transition},
         false <- expired?(e, now),
         {:ok, e} <-
           Retry.authorize_input(
             r,
             command["payload"],
             command["actor_id"],
             now,
             command["operation_id"]
           ) do
      {:ok, put_execution(r, %{e | "state" => if(open?(e), do: "pending", else: "ready")})}
    else
      true -> {:error, :expired}
      {:error, _} = error -> error
    end
  end

  def supply_result(r, p, now, statuses, source \\ :host) do
    e = r["execution"]
    effect = e["effects"][p["effect_id"]]

    with true <- Record.exact?(p, ~w(effect_id deferred_hash outcome result)),
         true <- e["state"] in ~w(pending uncertain) or {:error, :invalid_transition},
         true <- not (e["state"] == "pending" and expired?(e, now)) or {:error, :expired},
         true <- Deferral.deferred?(effect) or {:error, :decision_conflict},
         status = if(e["state"] == "pending", do: "deferred", else: "unknown"),
         true <-
           (effect["outcome"]["status"] == status and not Retry.retired?(e, p["effect_id"])) or
             {:error, :decision_conflict},
         true <- Deferral.hash(effect) == {:ok, p["deferred_hash"]},
         :ok <- Deferral.allow_supply(effect, now, source),
         true <-
           Record.outcome?(p["outcome"]) and Outcome.supplied?(p["outcome"]["data"]) and
             not Map.has_key?(p["outcome"]["data"], "supplied_revision") and
             p["outcome"]["data"]["deferred_hash"] === p["deferred_hash"] and
             p["outcome"]["status"] in statuses,
         :ok <- Deferral.allow_supplied_status(effect, p["outcome"]["status"]),
         true <-
           is_binary(p["result"]) and
             Outcome.hash(p["result"]) == {:ok, p["outcome"]["data"]["result_hash"]},
         {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(p["result"]),
         intent = effect["intent"],
         true <-
           part.tool_call_id === intent["call_id"] and
             part.tool_name === intent["payload"]["tool_name"] and
             Atom.to_string(part.status) == p["outcome"]["status"],
         :ok <- retained_result(part, source),
         runtime = e["progress"]["runtime"],
         {:ok, run_id, request} <- Retry.location(e, p["effect_id"]),
         call_id = part.tool_call_id,
         %{"cursor" => "batch", "model_request_id" => ^request, "outcomes" => outcomes} = node
         when not is_map_key(outcomes, call_id) <-
           Frame.node(runtime, run_id),
         runtime =
           Frame.put_node(runtime, run_id, put_in(node, ["outcomes", call_id], p["result"])),
         :ok <- validate_supply_frame(runtime, source) do
      r =
        Checkpoints.save_outcome(r, %{
          "effect_id" => p["effect_id"],
          "outcome" => put_in(p["outcome"], ~w(data supplied_revision), r["revision"] + 1),
          "snapshot" => r["snapshot"],
          "progress" => Map.put(e["progress"], "runtime", runtime)
        })

      state =
        cond do
          e["state"] == "uncertain" -> settled(r, now)
          open?(r["execution"]) -> "pending"
          true -> "ready"
        end

      with :ok <- supplied_capacity(r, run_id, state, source),
           do: {:ok, put_in(r, ["execution", "state"], state)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_command}
    end
  end

  defp retained_result(
         %{payload_omitted: %{"boundary" => "tool_return", "bytes" => bytes, "limit" => limit}},
         :host
       ),
       do: {:error, {:invalid_result, ExAgent.Retention.error(:tool_return, bytes, limit)}}

  defp retained_result(_, _), do: :ok

  defp validate_supply_frame(runtime, source) do
    case Frame.validate(runtime) do
      {:error, :invalid_continuation_frame} = error when source == :host ->
        if byte_size(Jason.encode!(runtime)) > Record.max_bytes(),
          do: {:error, :record_limit},
          else: error

      result ->
        result
    end
  end

  defp supplied_capacity(r, run_id, state, :host) when state in ["pending", "ready"] do
    limit = Map.get(r["execution"]["progress"], "checkpoint_command_limit", Record.max_bytes())

    case OutcomeReservation.check_supplied_result(r, run_id, limit) do
      {:error, reason} -> {:error, {:invalid_result, reason}}
      :ok -> :ok
    end
  end

  defp supplied_capacity(_, _, _, _), do: :ok

  # A decision is per call and never terminal: the run is ready once nothing
  # is open. Plain approve/deny keep the 2.x three-key payload; an edit adds
  # `args` and a denial may add `message`.
  def decide(r, p, actor_id, now) do
    e = r["execution"]
    approval = get_in(e, ["progress", "approvals", p["approval_id"]])
    extra = Map.drop(p, ~w(approval_id payload_hash decision))

    cond do
      not decision_payload?(p, extra) ->
        {:error, :invalid_command}

      e["state"] != "pending" ->
        {:error, :invalid_transition}

      expired?(e, now) ->
        {:error, :expired}

      not is_map(approval) or approval["payload_hash"] != p["payload_hash"] ->
        {:error, :approval_mismatch}

      not is_nil(approval["decision"]) ->
        {:error, :decision_conflict}

      true ->
        check =
          case extra do
            %{"args" => args} -> Frame.check_approval_edit(r, approval, args)
            _ -> :ok
          end

        with :ok <- check do
          {:ok, decision} = Approval.decision(p["decision"], actor_id, now, extra)
          e = put_in(e, ["progress", "approvals", p["approval_id"], "decision"], decision)
          {:ok, put_execution(r, %{e | "state" => if(open?(e), do: "pending", else: "ready")})}
        end
    end
  end

  defp decision_payload?(p, extra) do
    Record.exact?(p, ~w(approval_id payload_hash decision) ++ Map.keys(extra)) and
      case {p["decision"], extra} do
        {decision, extra} when decision in ~w(approve deny) and extra == %{} -> true
        {"approve", %{"args" => args}} when map_size(extra) == 1 -> is_map(args)
        {"deny", %{"message" => message}} when map_size(extra) == 1 -> Approval.message?(message)
        _ -> false
      end
  end

  defp valid_pause_approvals?(r, approvals, deferred?) do
    previous = Map.get(r["execution"]["progress"], "approvals", %{})
    added = Map.drop(approvals, Map.keys(previous))

    (map_size(added) > 0 or deferred?) and
      Enum.all?(previous, fn {id, value} -> approvals[id] === value end) and
      Enum.all?(added, fn {_, a} ->
        is_nil(a["decision"]) and a["requested_revision"] == r["revision"] + 1
      end)
  end

  def pause_fields(payload, fields) do
    if OpenTelemetry.valid_span_ids?(payload["pause_trace"]),
      do: ["pause_trace" | fields],
      else: fields
  end

  def pause_execution(r, payload) do
    execution = Map.merge(release(r["execution"], "pending"), Map.take(payload, ["pause_trace"]))
    put_execution(r, execution)
  end
end
