defmodule ExAgent.Continuation.Frame.Delegation do
  @moduledoc false

  alias ExAgent.Message
  alias ExAgent.Continuation.{Frame, Outcome, Record, ScopeLedger, ToolEvidence}
  alias ExAgent.Continuation.Frame.Tree

  def validate_scope(%{"frame_version" => 3, "scope" => %{"scope_version" => 1}} = frame) do
    if Map.has_key?(frame, "children"), do: {:error, :invalid_continuation_frame}, else: :ok
  end

  def validate_scope(%{
        "frame_version" => 3,
        "scope" => scope,
        "run_id" => run_id,
        "children" => children
      }) do
    with :ok <- ScopeLedger.validate(scope),
         true <- scope["root_run_id"] === run_id and is_map(children),
         true <- Enum.sort(Map.keys(scope["nodes"])) == Enum.sort([run_id | Map.keys(children)]),
         true <- Enum.all?(children, fn {id, child} -> valid_child?(id, child, scope) end),
         bindings =
           Enum.map(children, fn {_, child} ->
             {child["parent_run_id"], child["parent_request_id"], child["call"]["call_id"]}
           end),
         true <- length(bindings) == MapSet.size(MapSet.new(bindings)) do
      :ok
    else
      _ -> {:error, :invalid_continuation_frame}
    end
  end

  def validate_scope(_), do: {:error, :invalid_continuation_frame}

  defp valid_child?(id, child, scope) do
    Record.exact?(
      child,
      ~w(parent_run_id parent_request_id parent_response parent_result call definition policy model_ref deadline_at frame snapshot result result_omitted outcome status)
    ) and
      child["parent_run_id"] === scope["nodes"][id]["parent_run_id"] and
      Record.text?(child["parent_request_id"]) and
      is_binary(child["parent_response"]) and
      (is_nil(child["parent_result"]) or is_binary(child["parent_result"])) and
      Enum.all?(~w(definition policy model_ref), &Record.reference?(child[&1])) and
      Record.nullable_timestamp?(child["deadline_at"]) and
      child["status"] in ~w(running paused completed) and
      Record.exact?(child["call"], ~w(call_id tool_name args schema_hash call_hash)) and
      Enum.all?(~w(call_id tool_name schema_hash call_hash), &Record.text?(child["call"][&1])) and
      is_map(child["call"]["args"]) and child["frame"]["run_id"] === id and
      child["frame"]["frame_version"] === 3 and not Map.has_key?(child["frame"], "children") and
      Frame.validate(child["frame"]) == :ok and
      Tree.node_scope_matches?(child["frame"]["scope"], scope, id) and
      ((child["status"] == "completed" and child["frame"]["cursor"] == "finish") or
         (child["status"] != "completed" and is_nil(child["parent_result"]) and
            is_nil(child["result"]) and
            is_nil(child["result_omitted"]) and is_nil(child["outcome"])))
  end

  def node_transition(previous, current, id) do
    with %{"children" => old} <- previous,
         %{"children" => children} <- current,
         true <- id != current["run_id"] and Map.has_key?(children, id),
         :ok <- Frame.validate(current),
         true <- ToolEvidence.transition?(previous, current, "node_checkpoint"),
         true <-
           Map.drop(previous, ~w(scope children tool_batches)) ===
             Map.drop(current, ~w(scope children tool_batches)),
         true <-
           Enum.sort(Map.keys(Map.delete(old, id))) ==
             Enum.sort(Map.keys(Map.delete(children, id))),
         true <-
           Enum.all?(Map.delete(old, id), fn {key, child} ->
             without_scope(child) === without_scope(children[key])
           end),
         true <-
           is_nil(old[id]) or
             Map.drop(old[id], ~w(frame snapshot status result result_omitted)) ===
               Map.drop(children[id], ~w(frame snapshot status result result_omitted)),
         true <- is_nil(old[id]) or old[id]["status"] != "completed" or old[id] === children[id] do
      :ok
    else
      _ -> {:error, :invalid_node_checkpoint}
    end
  end

  defp without_scope(child), do: put_in(child, ["frame", "scope"], nil)

  def validate_child_binding(record, id) do
    runtime = record["execution"]["progress"]["runtime"]
    child = runtime["children"][id]
    parent_id = child["parent_run_id"]
    parent = Tree.node(runtime, parent_id)

    snapshot =
      if parent_id == runtime["run_id"],
        do: record["snapshot"],
        else: runtime["children"][parent_id]["snapshot"]

    request = child["parent_request_id"]
    {:ok, digest} = Record.digest([parent_id, request, "model", request])
    effect = record["execution"]["effects"]["model-" <> digest]

    with true <- is_map(parent) and effect["state"] == "confirmed",
         {:ok, messages} <- Message.from_json(snapshot["message_history"]),
         {:ok, [%Message.Response{} = response]} <- Message.from_json(child["parent_response"]),
         true <-
           Outcome.hash(Message.to_json([response])) ==
             {:ok, effect["outcome"]["data"]["response_hash"]},
         %Message.Part.ToolCall{} = call <-
           Enum.find(
             Message.Response.tool_calls(response),
             &(&1.tool_call_id == child["call"]["call_id"])
           ),
         true <- call.tool_name == child["call"]["tool_name"],
         true <- Outcome.call_hash(call) == {:ok, child["call"]["call_hash"]},
         true <-
           parent["model_request_id"] != request or
             parent["selected_tools"][call.tool_name] == child["call"]["schema_hash"],
         :ok <- delegation_position(child, parent, messages, effect) do
      :ok
    else
      _ -> {:error, :continuation_delegation_mismatch}
    end
  rescue
    _ -> {:error, :continuation_delegation_mismatch}
  end

  defp delegation_position(child, parent, messages, effect) do
    call = child["call"]

    current? =
      parent["model_request_id"] == child["parent_request_id"] and parent["cursor"] == "batch"

    bytes =
      if current? do
        parent["outcomes"][call["call_id"]]
      else
        case Enum.at(messages, effect["intent"]["payload"]["history_index"] + 1) do
          %Message.Request{parts: parts} ->
            case Enum.find(
                   parts,
                   fn
                     %Message.Part.ToolReturn{tool_call_id: id} -> id == call["call_id"]
                     _ -> false
                   end
                 ) do
              %Message.Part.ToolReturn{} = part -> Outcome.encode(part)
              _ -> child["parent_result"]
            end

          _ ->
            child["parent_result"]
        end
      end

    case child["outcome"] do
      nil ->
        if current? and is_nil(bytes), do: :ok, else: {:error, :continuation_delegation_mismatch}

      %{"data" => data} ->
        raw = %Message.Part.ToolReturn{
          tool_name: call["tool_name"],
          tool_call_id: call["call_id"],
          status: :succeeded,
          content: child["result"]
        }

        if child["status"] == "completed" and delegation_result?(child, bytes) and
             bytes === child["parent_result"] and Outcome.valid?(data) and
             Outcome.hash(raw) == {:ok, data["raw_hash"]} and
             Outcome.hash(bytes) == {:ok, data["result_hash"]},
           do: :ok,
           else: {:error, :continuation_delegation_mismatch}

      _ ->
        {:error, :continuation_delegation_mismatch}
    end
  end

  def delegation_matches?(record, frame, call, bytes) do
    runtime = Tree.tree_runtime(record)

    case Tree.child_for(runtime, frame["run_id"], frame["model_request_id"], call.tool_call_id) do
      {_, %{"status" => "completed", "outcome" => %{"data" => data}} = child} ->
        raw = %Message.Part.ToolReturn{
          tool_name: call.tool_name,
          tool_call_id: call.tool_call_id,
          status: :succeeded,
          content: child["result"]
        }

        delegation_result?(child, bytes) and Outcome.valid?(data) and
          Outcome.hash(raw) == {:ok, data["raw_hash"]} and
          Outcome.hash(bytes) == {:ok, data["result_hash"]} and
          Outcome.call_hash(call) == {:ok, child["call"]["call_hash"]}

      _ ->
        false
    end
  end

  defp delegation_result?(child, bytes) when is_binary(bytes) do
    with {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{} = part]}]} <-
           Message.from_json(bytes) do
      child["outcome"]["status"] == Atom.to_string(part.status) and
        Outcome.final_status?("succeeded", child["outcome"]["status"], part)
    else
      _ -> false
    end
  end

  defp delegation_result?(_, _), do: false
end
