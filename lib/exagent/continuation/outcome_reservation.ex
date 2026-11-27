defmodule ExAgent.Continuation.OutcomeReservation do
  @moduledoc false
  alias ExAgent.{Message, Retention}
  alias ExAgent.Continuation.{Checkpoint, Frame, Outcome, Retry, Transition}
  alias ExAgent.Message.{Part, Usage}

  # Both simulated records and their receipts stay inside this sizing check.
  @spec check(map(), map(), {binary(), :agent, binary()}, pos_integer(), integer()) ::
          :ok | {:error, term()}
  def check(record, %{"operation" => "begin_effect"} = command, key, limit, now) do
    with {:ok, %{record: projected}} <-
           Transition.apply(record, key, record["revision"], command, now) do
      reserve_outcome(projected, command["payload"]["effect_id"], key, limit, now)
    end
  end

  # Reserve a concrete worst-case minimal outcome command before every owned IO.
  # Each pending tool gets its real IDs and marker. ToolReturn's existing history
  # codec omits contributed Usage: the ledger, not that encoded part, owns it.
  # A 4096-control-byte placeholder dominates actual Usage ETF <=4096 and its JSON
  # expansion in each ledger contribution, aggregate and model-response slot.
  defp reserve_outcome(projected, effect_id, {namespace, :agent, id} = key, limit, now) do
    command = reserved_command(projected, effect_id, limit)
    revision = projected["revision"]

    with :ok <-
           Retention.check(Checkpoint.token(namespace, id, revision, command), limit, :checkpoint),
         {:ok, _} <- Transition.apply(projected, key, revision, command, now) do
      :ok
    end
  end

  # Size the next model checkpoint with the returns already present in the
  # paused batch. The shadow data reuses the writer's usage and delegation
  # reservation and never becomes a journal entry or an executable request.
  def check_supplied_result(record, run_id, limit) do
    runtime = record["execution"]["progress"]["runtime"]
    node = Frame.node(runtime, run_id)
    request = node["model_request_id"]
    operations = runtime["scope"]["operations"]
    child = runtime["children"][run_id]
    snapshot = if child, do: child["snapshot"], else: record["snapshot"]

    with %{} = operation <- Enum.find(operations, &(&1["id"] == ["model", request])),
         {:ok, messages} <- Message.from_json(snapshot["message_history"]),
         %Message.Response{} = response <- List.last(messages) do
      parts =
        for call <- Message.Response.tool_calls(response),
            %Part.ToolReturn{} = part <- [Frame.outcome_evidence(node, call.tool_call_id)],
            do: part

      returned = %Message.Request{parts: parts, run_id: run_id, timestamp: response.timestamp}
      snapshot = %{snapshot | "message_history" => Message.to_json(messages ++ [returned])}
      model = "supply-preview-" <> request
      node = %{node | "cursor" => "request", "model_request_id" => model, "outcomes" => %{}}

      runtime =
        runtime
        |> Frame.put_node(run_id, node)
        |> put_in(
          ["scope", "operations"],
          operations ++ [%{operation | "id" => ["model", model]}]
        )

      {runtime, snapshot} =
        if child,
          do: {put_in(runtime, ["children", run_id, "snapshot"], snapshot), record["snapshot"]},
          else: {runtime, snapshot}

      effect = %{
        "state" => "running",
        "intent" => %{"kind" => "model", "call_id" => model, "payload" => %{"run_id" => run_id}}
      }

      projected =
        record
        |> Map.put("snapshot", snapshot)
        |> put_in(["execution", "progress", "runtime"], runtime)
        |> put_in(["execution", "effects", model], effect)
        |> put_in(["execution", "owner_id"], "owner-" <> String.duplicate("x", 22))
        |> put_in(["execution", "attempt_id"], "attempt-" <> String.duplicate("x", 22))

      [namespace, "agent", id] = record["key"]
      command = reserved_command(projected, model, limit)

      Retention.check(
        Checkpoint.token(namespace, id, record["revision"], command),
        limit,
        :checkpoint
      )
    else
      # A batch without model history can only be sized by the resumed writer.
      _ -> :ok
    end
  end

  defp reserved_command(projected, effect_id, limit) do
    usage =
      Usage.qualify(%Usage{
        input_tokens: 0,
        output_tokens: 0,
        details: %{"reservation" => String.duplicate(<<1>>, Retention.usage_bytes())}
      })

    progress = projected["execution"]["progress"]
    frame = reserve_delegations(progress["runtime"], limit)

    active_effects =
      Map.reject(projected["execution"]["effects"], fn {id, _} ->
        Retry.retired?(projected["execution"], id)
      end)

    {frame, operations} =
      Enum.reduce(active_effects, {frame, frame["scope"]["operations"]}, fn
        {id, %{"state" => "running", "intent" => %{"kind" => "tool"} = intent}}, {f, ops} ->
          part = %Part.ToolReturn{
            tool_name: intent["payload"]["tool_name"],
            tool_call_id: intent["call_id"],
            status: :validation_error,
            content: nil,
            usage: usage,
            payload_omitted: Retention.marker(:checkpoint, Retention.max_measurement(), limit)
          }

          op = reserved_tool_usage(f, intent, usage, id)

          {Frame.put_outcome(f, Map.get(intent["payload"], "run_id", f["run_id"]), part),
           ops ++ [op]}

        _, acc ->
          acc
      end)

    operations = reserve_model_usage(operations, active_effects, frame, usage)
    frame = put_in(frame, ["scope", "operations"], operations)
    frame = reserve_node_copies(frame, usage)
    # Model IO needs room for qualified usage even if its response cannot fit;
    # that case is uncertain rather than replaying a response we did not retain.
    progress =
      progress
      |> Map.put("runtime", frame)
      |> Map.put("outcome_usage_reserve", Usage.to_map(usage))

    snapshot = Map.put(projected["snapshot"], "usage", Usage.to_map(usage))

    {snapshot, progress} =
      reserve_model_responses(snapshot, progress, active_effects, usage, limit)

    payload =
      Map.merge(
        Map.take(projected["execution"], ~w(owner_id attempt_id fence)),
        %{
          "effect_id" => effect_id,
          "outcome" => %{
            "status" => "validation_error",
            "data" =>
              if(projected["execution"]["effects"][effect_id]["intent"]["kind"] == "tool",
                do: %{
                  "runtime_outcome_version" => 1,
                  "phase" => "raw",
                  "raw_hash" => String.duplicate("f", 64),
                  "result_hash" => String.duplicate("f", 64)
                },
                else: %{
                  "runtime_model_version" => 1,
                  "response_hash" => String.duplicate("f", 64),
                  "model_state_hash" => String.duplicate("f", 64),
                  "state_available" => true
                }
              )
          },
          "snapshot" => snapshot,
          "progress" => progress
        }
      )

    projected_outcome(projected, payload)
  end

  # Use the same encoded width as a real command. The simulation must charge
  # a new receipt even if the host has already used one of these operation IDs.
  defp projected_outcome(projected, payload) do
    receipts = projected["receipts"]

    Enum.find_value(0..map_size(receipts), fn nonce ->
      command =
        Checkpoint.runtime_command(projected["record_id"], "outcome", payload, <<nonce::128>>)

      unless Map.has_key?(receipts, command["operation_id"]), do: command
    end)
  end

  defp reserved_tool_usage(frame, intent, usage, id) do
    run_id = Map.get(intent["payload"], "run_id", frame["run_id"])
    request = Map.get(intent["payload"], "model_request_id", frame["model_request_id"])

    op = %{
      "id" =>
        if(intent["payload"]["retry_of"],
          do: ["tool", request, intent["call_id"], id],
          else: ["tool", request, intent["call_id"]]
        ),
      "usage" => Usage.to_map(usage),
      "complete" => false
    }

    if Map.has_key?(frame, "children") do
      Map.merge(op, %{
        "run_id" => run_id,
        "terminal_usage" => Usage.to_map(usage),
        "ancestors" => reserve_ancestors(frame["scope"]["nodes"], run_id, Usage.to_map(usage))
      })
    else
      op
    end
  end

  defp reserve_delegations(frame, limit) do
    Enum.reduce(Map.get(frame, "children", %{}), frame, fn {id, child}, runtime ->
      if child["outcome"] && child["outcome"]["data"]["phase"] == "final" do
        runtime
      else
        marker = Retention.marker(:checkpoint, Retention.max_measurement(), limit)

        part = %Part.ToolReturn{
          tool_name: child["call"]["tool_name"],
          tool_call_id: child["call"]["call_id"],
          status: :succeeded,
          content: nil,
          payload_omitted: marker
        }

        {:ok, outcome} = Outcome.new(part, "final")

        runtime
        |> Frame.put_outcome(child["parent_run_id"], part)
        |> put_in(["children", id, "result_omitted"], marker)
        |> put_in(["children", id, "parent_result"], Outcome.encode(part))
        |> put_in(["children", id, "outcome"], outcome)
      end
    end)
  end

  defp reserve_model_usage(operations, effects, frame, usage) do
    ids =
      for {_, %{"state" => "running", "intent" => %{"kind" => "model", "call_id" => id}}} <-
            effects,
          into: MapSet.new(),
          do: id

    Enum.map(operations, fn op ->
      case op["id"] do
        ["model", id] ->
          if MapSet.member?(ids, id) do
            if Map.has_key?(frame, "children"),
              do:
                op
                |> Map.put("usage", Usage.to_map(usage))
                |> Map.put("terminal_usage", Usage.to_map(usage))
                |> Map.update!(
                  "ancestors",
                  &Map.new(&1, fn {key, _} -> {key, Usage.to_map(usage)} end)
                ),
              else: Map.put(op, "usage", Usage.to_map(usage))
          else
            op
          end

        _ ->
          op
      end
    end)
  end

  defp reserve_node_copies(%{"children" => _} = frame, usage) do
    children =
      Map.new(frame["children"], fn {id, child} ->
        ops =
          for op <- frame["scope"]["operations"],
              op["run_id"] == id,
              do: %{
                "id" => op["id"],
                "usage" => op["ancestors"][id],
                "complete" => op["complete"]
              }

        child =
          if child["status"] == "completed" do
            child
          else
            child
            |> put_in(["frame", "scope", "operations"], ops)
            |> put_in(["snapshot", "usage"], Usage.to_map(usage))
          end

        {id, child}
      end)

    Map.put(frame, "children", children)
  end

  defp reserve_node_copies(frame, _), do: frame

  defp reserve_model_responses(snapshot, progress, effects, usage, limit) do
    Enum.reduce(effects, {snapshot, progress}, fn
      {_, %{"state" => "running", "intent" => %{"kind" => "model", "payload" => intent}}},
      {snapshot, progress} ->
        root? = intent["run_id"] == progress["runtime"]["run_id"]

        saved =
          if root?,
            do: snapshot,
            else: progress["runtime"]["children"][intent["run_id"]]["snapshot"]

        {:ok, messages} = Message.from_json(saved["message_history"])

        omitted = %Message.Response{
          parts: [],
          usage: usage,
          payload_omitted: Retention.marker(:checkpoint, Retention.max_measurement(), limit)
        }

        saved = Map.put(saved, "message_history", Message.to_json(messages ++ [omitted]))

        if root?,
          do: {saved, progress},
          else:
            {snapshot,
             put_in(progress, ["runtime", "children", intent["run_id"], "snapshot"], saved)}

      _, acc ->
        acc
    end)
  end

  defp reserve_ancestors(_, nil, _), do: %{}

  defp reserve_ancestors(nodes, id, usage),
    do: Map.put(reserve_ancestors(nodes, nodes[id]["parent_run_id"], usage), id, usage)
end
