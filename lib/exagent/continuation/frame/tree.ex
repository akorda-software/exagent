defmodule ExAgent.Continuation.Frame.Tree do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Message}
  alias ExAgent.Continuation.{Record, Retry, ScopeLedger}
  alias ExAgent.Tool.Identity

  def node(frame, run_id) do
    if frame["run_id"] == run_id, do: frame, else: get_in(frame, ["children", run_id, "frame"])
  end

  def put_node(frame, run_id, node) do
    if frame["run_id"] == run_id,
      do: node,
      else: put_in(frame, ["children", run_id, "frame"], node)
  end

  def child_for(%{"frame_version" => durable_version} = frame, run_id, request_id, call_id)
      when durable_version in [10, 11] do
    Enum.find(frame["children"], fn {_, child} ->
      child["link"]["kind"] == "delegate" and child["parent_run_id"] == run_id and
        child["link"]["parent_request_id"] == request_id and child["link"]["call_id"] == call_id
    end)
  end

  def child_for(frame, run_id, request_id, call_id) do
    Enum.find(Map.get(frame, "children", %{}), fn {_, child} ->
      child["parent_run_id"] == run_id and child["parent_request_id"] == request_id and
        child["call"]["call_id"] == call_id
    end)
  end

  def with_scope(%{"children" => nodes} = frame, scope) when nodes != %{} do
    {:ok, node_scopes} = ScopeLedger.node_data_by_id(scope)

    children =
      Map.new(nodes, fn {id, child} ->
        {id, put_in(child, ["frame", "scope"], Map.fetch!(node_scopes, id))}
      end)

    frame |> Map.put("scope", scope) |> Map.put("children", children)
  end

  def with_scope(frame, scope), do: Map.put(frame, "scope", scope)

  def child_record(record, id) do
    root = record["execution"]
    child = root["progress"]["runtime"]["children"][id]

    execution =
      root
      |> Map.merge(Map.take(child, ~w(definition policy model_ref)))
      |> Map.put("run_id", id)
      |> Map.put("state", child_state(root, child))
      |> put_in(["progress", "runtime"], child["frame"])

    %{record | "execution" => execution, "snapshot" => child["snapshot"]}
    |> Map.put(:trusted_tree_record, record)
  end

  defp child_state(_, %{"status" => "completed"}), do: "completed"
  defp child_state(%{"execution_version" => 1, "state" => "pending"}, _), do: "pending"
  defp child_state(_, _), do: "ready"

  def delegation_path(%{"execution_version" => 1, "run_id" => root} = execution, run_id) do
    delegation_path(root, run_id, Record.tree_children(execution), [])
  end

  def delegation_path(_, _), do: []

  def put_delegation_path(map, execution, run_id) do
    case delegation_path(execution, run_id) do
      [] -> map
      path -> Map.put(map, :delegation_path, path)
    end
  end

  defp delegation_path(root, root, _, path), do: path

  defp delegation_path(root, run_id, children, path) do
    case Map.pop(children, run_id) do
      {%{
         "parent_run_id" => parent,
         "parent_request_id" => request,
         "call" => %{"call_id" => call, "tool_name" => tool}
       }, remaining} ->
        step = %{
          parent_run_id: parent,
          run_id: run_id,
          call_ref: Identity.call_ref(parent, request, call),
          call_id: call,
          tool_name: tool
        }

        delegation_path(root, parent, remaining, [step | path])

      _ ->
        []
    end
  end

  def node_scope_matches?(own, scope, id) do
    with {:ok, expected} <- ScopeLedger.node_data(scope, id) do
      node_scope_matches?(own, expected)
    else
      _ -> false
    end
  end

  def node_scope_matches?(own, expected) do
    Map.delete(own, "operations") === Map.delete(expected, "operations") and
      MapSet.new(own["operations"]) == MapSet.new(expected["operations"]) and
      length(own["operations"]) == length(expected["operations"])
  end

  def restore_scope(scope, %{"scope" => %{"scope_version" => 2} = data}),
    do: ExecutionScope.restore_tree(scope, data)

  def export_scope(scope, %{"scope" => %{"scope_version" => 2}}),
    do: ExecutionScope.export_tree(scope)

  def position_scope(%{"scope" => %{"scope_version" => 1} = data}),
    do: {:ok, %{requests: data["requests"], batches: data["batches"]}}

  def position_scope(%{"scope" => %{"scope_version" => 2} = data, "run_id" => run_id}),
    do: ScopeLedger.node_position(data, run_id)

  def tree_runtime(record) do
    record = Map.get(record, :trusted_tree_record, record)
    record["execution"]["progress"]["runtime"]
  end

  # Validate the reverse edges too: a self-consistent smaller graph must never
  # hide a committed child request/approval and turn it into a new delegation.
  def graph_evidence(record) do
    runtime = record["execution"]["progress"]["runtime"]
    root = runtime["run_id"]
    children = Map.get(runtime, "children", %{})
    ids = MapSet.new([root | Map.keys(children)])
    scope = runtime["scope"]

    operations = scope["operations"]

    requests =
      for op <- operations,
          match?(["model", _], op["id"]),
          into: MapSet.new(),
          do: {op["run_id"], Enum.at(op["id"], 1)}

    models =
      Enum.filter(record["execution"]["effects"], fn {_, effect} ->
        effect["intent"]["kind"] == "model"
      end)

    with true <- Retry.valid?(record["execution"]),
         true <-
           Enum.all?(models, fn {id, effect} ->
             intent = effect["intent"]
             run = intent["payload"]["run_id"]
             request = intent["call_id"]

             MapSet.member?(ids, run) and MapSet.member?(requests, {run, request}) and
               intent["payload"]["phase"] == "model_dispatch" and
               id == journal_id(run, request, "model", request)
           end),
         {:ok, tools} <- journal_tools(record, models),
         true <-
           Enum.all?(operations, fn op ->
             case op["id"] do
               ["model", request] ->
                 Enum.any?(models, fn {_, effect} ->
                   effect["intent"]["call_id"] == request and
                     effect["intent"]["payload"]["run_id"] == op["run_id"]
                 end)

               ["tool", request, call] ->
                 MapSet.member?(tools, {op["run_id"], request, call})

               ["tool", request, call, attempt] ->
                 MapSet.member?(tools, {op["run_id"], request, call}) and
                   match?(
                     %{"intent" => %{"kind" => "tool", "call_id" => ^call}},
                     record["execution"]["effects"][attempt]
                   ) and
                   Enum.any?(
                     Map.get(scope, "retry_batches", []),
                     &(&1 === %{
                         "id" => attempt,
                         "run_id" => op["run_id"],
                         "request_id" => request
                       })
                   )

               _ ->
                 false
             end
           end),
         true <-
           Enum.all?(Map.get(scope, "retry_batches", []), fn batch ->
             plan = Retry.incoming(record["execution"], batch["id"])

             is_map(plan) and plan["kind"] == "tool" and plan["node_id"] == batch["run_id"] and
               plan["request_id"] == batch["request_id"] and
               Map.has_key?(record["execution"]["effects"], batch["id"])
           end),
         true <-
           Enum.all?(Map.get(record["execution"]["progress"], "approvals", %{}), fn {id, approval} ->
             run = approval["run_id"]
             refs = if run == root, do: record["execution"], else: children[run]

             MapSet.member?(ids, run) and approval["definition"] === refs["definition"] and
               approval["policy"] === refs["policy"] and
               Enum.any?(models, fn {_, effect} ->
                 request = effect["intent"]["call_id"]

                 effect["intent"]["payload"]["run_id"] == run and
                   id == journal_id(run, request, "approval", approval["call_id"])
               end)
           end) do
      :ok
    else
      _ -> {:error, :continuation_orphaned_evidence}
    end
  rescue
    _ -> {:error, :continuation_orphaned_evidence}
  end

  defp journal_tools(record, models) do
    Enum.reduce_while(record["execution"]["effects"], {:ok, MapSet.new()}, fn
      {_, %{"intent" => %{"kind" => "model"}}}, acc ->
        {:cont, acc}

      {id, %{"intent" => %{"kind" => "tool", "call_id" => call, "payload" => payload}}},
      {:ok, tools} ->
        canonical_id = Retry.canonical_id(record["execution"], id)

        candidates =
          for {_, model} <- models,
              run = model["intent"]["payload"]["run_id"],
              request = model["intent"]["call_id"],
              canonical_id == journal_id(run, request, "tool", call),
              do: {run, request, call}

        case candidates do
          [{run, request, ^call} = binding] ->
            retry_reserved? =
              is_nil(payload["retry_of"]) or
                Enum.any?(
                  Map.get(
                    record["execution"]["progress"]["runtime"]["scope"],
                    "retry_batches",
                    []
                  ),
                  &(&1 === %{"id" => id, "run_id" => run, "request_id" => request})
                )

            if payload["phase"] in ~w(dispatch pre_dispatch) and
                 retry_reserved? and
                 (not Map.has_key?(payload, "run_id") or payload["run_id"] == run) and
                 (not Map.has_key?(payload, "model_request_id") or
                    payload["model_request_id"] == request),
               do: {:cont, {:ok, MapSet.put(tools, binding)}},
               else: {:halt, {:error, :continuation_orphaned_evidence}}

          _ ->
            {:halt, {:error, :continuation_orphaned_evidence}}
        end

      _, _ ->
        {:halt, {:error, :continuation_orphaned_evidence}}
    end)
  end

  def journal_id(run, request, kind, call) do
    {:ok, hash} = Record.digest([run, request, kind, call])
    kind <> "-" <> hash
  end

  # Preserve the established empty/absent snapshot projection; once any observed
  # usage exists, ScopeLedger owns the exact ancestral sum (including nil coverage).
  def usage10(scope, id) do
    if Enum.any?(scope["operations"], &(not is_nil(&1["ancestors"][id]))) do
      {:ok, usage} = ScopeLedger.usage(scope, id)
      Message.Usage.to_map(usage)
    else
      ExAgent.SnapshotData.usage_map(nil)
    end
  end

  def request_data10(record, run, request) do
    Enum.find_value(record["execution"]["effects"], fn {_, effect} ->
      if effect["intent"]["kind"] == "model" and effect["intent"]["call_id"] == request and
           effect["intent"]["payload"]["run_id"] == run,
         do: effect["intent"]["payload"]["request_data"]
    end)
  end
end
