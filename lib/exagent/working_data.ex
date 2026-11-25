defmodule ExAgent.WorkingData do
  @moduledoc false
  # The two built-in working-data capabilities share a node-local ETS owner.
  # A structural node may resume with an earlier call still awaiting approval
  # after a later call has settled. Refuse that stale mutation so confirmed
  # changes have the same order live and in a restored materialized view.
  alias ExAgent.{ExecutionScope, Plan, Workspace}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Continuation.{Retry, ToolEvidence}

  def get(%{execution_scope: %ExecutionScope{} = scope} = ctx, key, default) do
    case ExecutionScope.working_get(scope, key) do
      {:ok, nil} -> {:ok, elem(Map.get(ctx.restored_working_data, key, {nil, default}), 1)}
      other -> other
    end
  end

  def get(_, _, _), do: {:error, :unavailable}

  def put(%{execution_scope: %ExecutionScope{} = scope} = ctx, key, value) do
    with %Response{parts: parts} <- List.last(ctx.messages),
         index when is_integer(index) <-
           Enum.find_index(
             parts,
             &match?(%Part.ToolCall{tool_call_id: id} when id == ctx.tool_call_id, &1)
           ) do
      position = {ctx.run_step, index}

      case Map.get(ctx.restored_working_data, key) do
        {previous, _} when previous >= position -> {:error, :conflict}
        _ -> ExecutionScope.working_put(scope, key, position, value)
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  def put(_, _, _), do: {:error, :unavailable}

  # Reconstruct only in-memory data from the journal. Never call a tool or
  # backend, even for a file mounted through the same workspace capability.
  def restore(caps, record, run, messages) do
    plan = Enum.find(caps, &is_struct(&1, Plan))
    workspace = Enum.find(caps, &is_struct(&1, Workspace))

    if plan || workspace do
      changes = confirmed_changes(record["execution"], run, messages)

      Enum.reduce_while(changes, {:ok, %{}}, fn {pos, _key, name, args}, {:ok, data} ->
        case restore_change(name, args, plan, workspace, pos, data) do
          {:ok, next} -> {:cont, {:ok, next}}
          _ -> {:halt, {:error, :invalid_scope_checkpoint}}
        end
      end)
    else
      {:ok, %{}}
    end
  end

  # A completed response can contain several writes. The transcript establishes
  # their order and the confirmed dispatch supplies the reviewer's effective args.
  def plan_sources(execution, run, messages) do
    for {{step, _index}, key, "write_todos", %{"items" => items}} <-
          confirmed_changes(execution, run, messages),
        into: %{},
        do: {step, {key, items}}
  end

  defp confirmed_changes(execution, run, messages) do
    requests =
      for {_, effect} <- execution["effects"],
          intent = effect["intent"],
          payload = intent["payload"],
          intent["kind"] == "model" and payload["run_id"] == run and succeeded?(effect),
          into: %{},
          do: {payload["history_index"], {payload["step"], intent["call_id"]}}

    for {%Response{parts: parts}, i} <- Enum.with_index(messages),
        {step, request} <- List.wrap(requests[i]),
        {%Part.ToolCall{tool_call_id: id, tool_name: name}, index} <- Enum.with_index(parts),
        name in ~w(write_todos write_file edit_file),
        key = Retry.active_id(execution, ToolEvidence.effect_id(run, request, id)),
        effect = execution["effects"][key],
        succeeded?(effect),
        %{"phase" => "dispatch", "tool_name" => ^name, "args" => args} <- [
          effect["intent"]["payload"]
        ],
        do: {{step, index}, key, name, args}
  end

  defp succeeded?(effect),
    do: effect["state"] == "confirmed" and effect["outcome"]["status"] == "succeeded"

  defp restore_change("write_todos", %{"items" => items}, %Plan{} = cap, _, pos, data) do
    if Plan.valid?(cap, items),
      do: {:ok, Map.put(data, :plan, {pos, Plan.detach(items)})},
      else: :error
  end

  defp restore_change(name, args, _, %Workspace{} = cap, pos, data)
       when name in ~w(write_file edit_file),
       do: Workspace.restore_scratch(cap, name, args, pos, data)

  defp restore_change(_, _, _, _, _, data), do: {:ok, data}
end
