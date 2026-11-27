defmodule ExAgent.Continuation.Frame.Workflow do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Retention}

  alias ExAgent.Continuation.{
    Authority,
    Frame,
    OutputResolution,
    Record,
    ScopeLedger,
    ToolEvidence
  }

  alias ExAgent.Continuation.Frame.Tree
  alias ExAgent.Coordination.Flow.Manifest
  alias ExAgent.Coordination.WorkflowBinding
  alias ExAgent.Tool.JSON

  def capture_structural(run, config) do
    with %{run_id: run_id, execution_scope: %ExecutionScope{} = scope, input: input} <- run,
         true <- scope.run_id === run_id and scope.root_run_id === run_id,
         {:error, :structural_scope_effect} <- ExecutionScope.check_request(scope),
         :ok <- ExecutionScope.check(scope),
         {:ok, binding} <- ExAgent.Coordination.Composition.trusted_binding(config.composition),
         {:ok, input} <- JSON.normalize(input),
         {:ok, _} <- JSON.encoded_result(input),
         {:ok, ledger} <- ExecutionScope.export_tree(scope),
         {:ok, authority} <- ExecutionScope.authority(scope),
         frame = %{
           "frame_version" => 10,
           "kind" => "sequence",
           "cursor" => "empty",
           "run_id" => run_id,
           "binding" => binding,
           "input" => input,
           "scope" => ledger,
           "children" => %{},
           "output_resolutions" => %{},
           "tool_batches" => %{},
           "frontier" => %{"epoch" => 0, "state" => "open", "reason" => nil, "fatal" => nil},
           "authority" => %{
             run_id =>
               Map.put(
                 authority,
                 "checkpoint_limit",
                 Map.get(config, :max_checkpoint_bytes, Record.max_bytes())
               )
           }
         },
         frame =
           (if Map.has_key?(binding, "flow_definition_version") do
              capture_flow(frame)
            else
              frame
            end),
         :ok <- Frame.validate(frame) do
      {:ok, frame}
    else
      _ -> {:error, :invalid_structural_root}
    end
  end

  defp capture_flow(frame) do
    flow = %{
      "phase" => "idle",
      "selected" => [],
      "failures" => %{},
      "host_error" => nil,
      "result" => nil,
      "result_omitted" => nil
    }

    frame = %{frame | "frame_version" => 11, "kind" => "flow"}

    if frame["binding"]["kind"] == "map" do
      manifest = frame["input"]
      flow = %{flow | "phase" => "running", "selected" => Enum.map(manifest, & &1["id"])}

      frame
      |> Map.merge(%{"input" => nil, "cursor" => "running"})
      |> Map.put("flow", Map.put(flow, "manifest", manifest))
    else
      Map.put(frame, "flow", flow)
    end
  end

  defp output_coverage?(frame) do
    Enum.all?(frame["output_resolutions"], fn {request, entry} ->
      is_map(entry) and Record.text?(request) and entry["request_id"] === request and
        Map.has_key?(frame["children"], entry["run_id"])
    end)
  end

  # Grammar is independent of the narrower certificate in WorkflowEvidence. Neither
  # grammar nor command-level quiescence certifies live worker termination.

  def validate(%{"frame_version" => 11} = frame, previous) do
    with true <-
           Record.exact?(
             frame,
             ~w(frame_version kind cursor run_id binding input scope children output_resolutions tool_batches authority frontier flow)
           ),
         true <- frame["kind"] == "flow" and Record.text?(frame["run_id"]),
         :ok <- WorkflowBinding.validate_flow(frame["binding"]),
         true <- flow11?(frame),
         :ok <- durable_tree11(frame, previous),
         true <- frontier11?(frame),
         {:ok, bytes} <- JSON.encode_plain(frame),
         true <- byte_size(bytes) <= Record.max_bytes() do
      :ok
    else
      _ -> {:error, :invalid_continuation_frame}
    end
  rescue
    _ -> {:error, :invalid_continuation_frame}
  end

  def validate(%{"frame_version" => 10} = frame, previous) do
    with true <-
           Record.exact?(
             frame,
             ~w(frame_version kind cursor run_id binding input scope children output_resolutions tool_batches authority frontier)
           ),
         true <- frame["kind"] == "sequence" and Record.text?(frame["run_id"]),
         :ok <- WorkflowBinding.validate_stored(frame["binding"]),
         true <- is_map(frame["children"]) and map_size(frame["children"]) <= 255,
         true <- not Map.has_key?(frame["children"], frame["run_id"]),
         true <- Enum.all?(Map.keys(frame["children"]), &path10?(&1, frame, MapSet.new(), 0)),
         {:ok, node_scopes} <- ScopeLedger.node_data_by_id(frame["scope"]),
         true <- frame["scope"]["root_run_id"] === frame["run_id"],
         true <-
           Enum.sort(Map.keys(frame["scope"]["nodes"])) ===
             Enum.sort([frame["run_id"] | Map.keys(frame["children"])]),
         true <- Authority.valid?(frame),
         true <-
           Enum.all?(~w(operations batches retry_batches), fn key ->
             Enum.all?(frame["scope"][key], &Map.has_key?(frame["children"], &1["run_id"]))
           end),
         true <-
           Enum.all?(frame["children"], fn {id, node} ->
             node10?(id, node, frame, previous, node_scopes[id])
           end),
         true <- prefix10?(frame),
         true <- ToolEvidence.valid?(frame),
         true <- frontier10?(frame),
         true <- is_map(frame["output_resolutions"]) and output_coverage?(frame),
         {:ok, bytes} <- JSON.encode_plain(frame),
         true <- byte_size(bytes) <= Record.max_bytes() do
      :ok
    else
      _ -> {:error, :invalid_continuation_frame}
    end
  rescue
    _ -> {:error, :invalid_continuation_frame}
  end

  defp path10?(id, root, seen, depth) do
    cond do
      id === root["run_id"] ->
        depth <= 16

      depth >= 16 or MapSet.member?(seen, id) ->
        false

      not Record.text?(id) or not is_map(root["children"][id]) ->
        false

      true ->
        path10?(root["children"][id]["parent_run_id"], root, MapSet.put(seen, id), depth + 1)
    end
  end

  defp durable_tree11(frame, previous) do
    with true <- is_map(frame["children"]) and map_size(frame["children"]) <= 255,
         false <- Map.has_key?(frame["children"], frame["run_id"]),
         true <- Enum.all?(Map.keys(frame["children"]), &path10?(&1, frame, MapSet.new(), 0)),
         {:ok, node_scopes} <- ScopeLedger.node_data_by_id(frame["scope"]),
         true <- frame["scope"]["root_run_id"] === frame["run_id"],
         true <-
           Enum.sort(Map.keys(frame["scope"]["nodes"])) ===
             Enum.sort([frame["run_id"] | Map.keys(frame["children"])]),
         true <- Authority.valid?(frame),
         true <-
           Enum.all?(~w(operations batches retry_batches), fn k ->
             Enum.all?(frame["scope"][k], &Map.has_key?(frame["children"], &1["run_id"]))
           end),
         true <-
           Enum.all?(frame["children"], fn {id, node} ->
             node10?(id, node, frame, previous, node_scopes[id])
           end),
         true <- ToolEvidence.valid?(frame),
         true <- is_map(frame["output_resolutions"]) and output_coverage?(frame) do
      :ok
    else
      _ -> {:error, :invalid_continuation_frame}
    end
  end

  defp flow11?(root) do
    f = root["flow"]
    nodes = Enum.filter(root["children"], fn {_, n} -> n["link"]["kind"] == "step" end)
    selected = f["selected"]
    mapped? = root["binding"]["kind"] == "map"
    fields = ~w(phase selected failures host_error result result_omitted)

    Record.exact?(f, if(mapped?, do: ["manifest" | fields], else: fields)) and
      flow_selection11?(root) and
      length(nodes) == MapSet.size(MapSet.new(nodes, fn {_, n} -> n["link"]["step_id"] end)) and
      Enum.all?(nodes, fn {_, n} -> n["link"]["step_id"] in selected end) and
      Enum.all?(nodes, fn {_, n} ->
        n["status"] != "completed" or
          (is_nil(n["result_omitted"]) and
             byte_size(Jason.encode!(n["result"])) <= root["binding"]["max_branch_result_bytes"])
      end) and
      is_map(f["failures"]) and
      Enum.all?(f["failures"], fn {id, fatal} ->
        id in selected and fatal10?(fatal, root) and branch_id11(root, fatal["run_id"]) == id
      end) and
      Retention.marker!(f["result_omitted"]) === f["result_omitted"] and
      (is_nil(f["result_omitted"]) or is_nil(f["result"])) and
      (is_nil(f["result_omitted"]) or host_failure11?(root)) and
      (is_nil(f["host_error"]) or host_failure11?(root)) and
      case {f["phase"], root["cursor"]} do
        {phase, "empty"} when phase in ~w(idle selecting) ->
          not mapped? and root["children"] == %{} and selected == [] and is_nil(f["result"])

        {"running", "running"} ->
          (mapped? or selected != []) and is_nil(f["result"])

        {"merging", "running"} ->
          (mapped? or selected != []) and terminal_branches11?(root) and is_nil(f["result"])

        {"completed", "completed"} ->
          terminal_branches11?(root) and is_nil(f["result_omitted"]) and
            match?({:ok, _}, JSON.normalize(f["result"])) and
            byte_size(Jason.encode!(f["result"])) <= root["binding"]["max_result_bytes"]

        {"failed", "failed"} ->
          root["frontier"]["reason"] == "fatal" and
            (is_nil(f["host_error"]) or host_failure11?(root))

        _ ->
          false
      end
  end

  defp flow_selection11?(%{"binding" => %{"kind" => "map", "max_items" => limit}} = root) do
    flow = root["flow"]
    manifest = flow["manifest"]

    is_nil(root["input"]) and Manifest.valid?(manifest, limit) and
      flow["selected"] === Enum.map(manifest, & &1["id"])
  end

  defp flow_selection11?(root) do
    ids = Enum.map(root["binding"]["steps"], & &1["id"])
    selected = root["flow"]["selected"]

    is_list(selected) and selected === Enum.filter(ids, &(&1 in selected)) and
      length(selected) == MapSet.size(MapSet.new(selected)) and
      (selected == [] or root["binding"]["kind"] != "router" or length(selected) == 1) and
      (selected == [] or root["binding"]["kind"] != "parallel" or selected === ids)
  end

  @doc false
  def branch_descriptor11(%{"binding" => %{"kind" => "map", "template" => template}} = root, id) do
    root["flow"]["manifest"]
    |> Enum.with_index()
    |> Enum.find_value(fn {item, index} ->
      if item["id"] === id, do: {index, template, Manifest.prompt(item["input"])}
    end)
  end

  def branch_descriptor11(root, id) do
    root["binding"]["steps"]
    |> Enum.with_index()
    |> Enum.find_value(fn {step, index} ->
      if step["id"] === id, do: {index, step, root["input"]}
    end)
  end

  @doc false
  def branch_id11(root, id) do
    case root["children"][id] do
      %{"link" => %{"kind" => "step", "step_id" => branch}} -> branch
      %{"parent_run_id" => parent} -> branch_id11(root, parent)
      _ -> nil
    end
  end

  @doc false
  def terminal_branches11?(root) do
    Enum.all?(root["flow"]["selected"], fn id ->
      Enum.any?(root["children"], fn {_, n} ->
        n["link"]["step_id"] == id and n["status"] in ~w(completed failed cancelled)
      end)
    end)
  end

  defp frontier11?(root) do
    f = root["frontier"]

    Record.exact?(f, ~w(epoch state reason fatal)) and Record.counter?(f["epoch"]) and
      case {f["state"], f["reason"], f["fatal"]} do
        {"open", nil, nil} ->
          Enum.all?(root["children"], fn {_, n} ->
            n["status"] in ~w(running completed failed cancelled)
          end)

        {state, reason, fatal}
        when state in ~w(draining quiescent) and reason in ~w(approval fatal) ->
          f["epoch"] > 0 and
            if(reason == "approval", do: is_nil(fatal), else: fatal10?(fatal, root)) and
            (state != "quiescent" or
               Enum.all?(root["children"], fn {_, n} ->
                 n["status"] in ~w(suspended completed failed cancelled)
               end))

        _ ->
          false
      end
  end

  defp node10?(id, node, root, previous, expected_scope) do
    Record.exact?(
      node,
      ~w(parent_run_id link definition policy model_ref output_ref frame snapshot status result result_omitted error)
    ) and
      Enum.all?(~w(definition policy model_ref), &Record.reference?(node[&1])) and
      node["parent_run_id"] === root["scope"]["nodes"][id]["parent_run_id"] and
      node["frame"]["frame_version"] === 3 and node["frame"]["run_id"] === id and
      not Map.has_key?(node["frame"], "children") and
      (node["frame"] === previous["children"][id]["frame"] or Frame.validate(node["frame"]) == :ok) and
      Tree.node_scope_matches?(node["frame"]["scope"], expected_scope) and
      Retention.marker!(node["result_omitted"]) === node["result_omitted"] and
      (is_nil(node["result_omitted"]) or is_nil(node["result"])) and
      node_status10?(node) and descendants10?(id, node, root) and link10?(id, node, root)
  end

  defp descendants10?(id, node, root) do
    Enum.all?(root["children"], fn {_, child} ->
      child["parent_run_id"] != id or
        case node["status"] do
          "running" -> true
          "suspended" -> child["status"] in ~w(suspended completed failed cancelled)
          _ -> child["status"] in ~w(completed failed cancelled)
        end
    end)
  end

  defp node_status10?(node) do
    case node["status"] do
      "completed" ->
        node["frame"]["cursor"] == "finish" and is_nil(node["error"])

      status when status in ~w(running suspended) ->
        node["frame"]["cursor"] != "finish" and
          Enum.all?(~w(result result_omitted error), &is_nil(node[&1]))

      status when status in ~w(failed cancelled) ->
        node["frame"]["cursor"] != "finish" and is_nil(node["result"]) and
          is_nil(node["result_omitted"]) and not is_nil(node["error"]) and
          ToolEvidence.error?(node["error"])

      _ ->
        false
    end
  end

  defp link10?(_id, %{"link" => %{"kind" => "step"} = link} = node, root) do
    with true <- Record.exact?(link, ~w(kind step_id index input)),
         true <- Record.counter?(link["index"]),
         {step, input} <- linked_step_input(root, link) do
      node["parent_run_id"] === root["run_id"] and
        (step["input_kind"] == "host" or link["input"] === input) and
        Enum.all?(~w(definition policy model_ref output_ref), &(node[&1] === step[&1]))
    else
      _ -> false
    end
  end

  defp link10?(id, %{"link" => %{"kind" => "delegate"} = link} = node, root) do
    parent = node["parent_run_id"]
    batch = root["tool_batches"][ToolEvidence.key(parent, link["parent_request_id"])]
    call = batch["calls"][link["call_id"]]

    Record.exact?(link, ~w(kind parent_request_id call_id tool_name call_hash schema_hash args)) and
      Enum.all?(~w(parent_request_id call_id tool_name), &Record.text?(link[&1])) and
      is_nil(node["output_ref"]) and Map.has_key?(root["children"], parent) and
      call["source"] === %{"kind" => "child", "id" => id} and
      call["binding"] === Map.take(link, ~w(tool_name args schema_hash call_hash))
  end

  defp link10?(_, _, _), do: false

  defp linked_step_input(%{"frame_version" => 11} = root, %{"step_id" => id, "index" => index}) do
    case branch_descriptor11(root, id) do
      {^index, step, input} -> {step, input}
      _ -> nil
    end
  end

  defp linked_step_input(root, %{"step_id" => id, "index" => index}) do
    case Enum.at(root["binding"]["steps"], index) do
      %{"id" => ^id} = step ->
        input =
          if index == 0 do
            root["input"]
          else
            Enum.find_value(root["children"], fn {_, node} ->
              if node["link"]["kind"] == "step" and node["link"]["index"] === index - 1,
                do: node
            end)["result"]
          end

        {step, input}

      _ ->
        nil
    end
  end

  defp prefix10?(root) do
    steps =
      root["children"]
      |> Map.values()
      |> Enum.filter(&(&1["link"]["kind"] == "step"))
      |> Enum.sort_by(& &1["link"]["index"])

    count = length(steps)
    total = length(root["binding"]["steps"])
    indices = if count == 0, do: [], else: Enum.to_list(0..(count - 1))

    count <= total and Enum.map(steps, & &1["link"]["index"]) === indices and
      Enum.all?(
        Enum.drop(steps, -1),
        &(&1["status"] == "completed" and is_nil(&1["result_omitted"]))
      ) and
      case root["cursor"] do
        "empty" ->
          root["children"] == %{} and root["tool_batches"] == %{} and
            root["output_resolutions"] == %{}

        "running" ->
          count > 0 and
            (List.last(steps)["status"] in ~w(running suspended) or
               (List.last(steps)["status"] == "failed" and
                  root["frontier"]["state"] == "draining" and
                  root["frontier"]["reason"] == "fatal"))

        "between_steps" ->
          count > 0 and count < total and List.last(steps)["status"] == "completed"

        "completed" ->
          count == total and
            Enum.all?(root["children"], fn {_, n} -> n["status"] == "completed" end)

        "failed" ->
          root["frontier"]["state"] == "quiescent" and root["frontier"]["reason"] == "fatal"

        _ ->
          false
      end
  end

  defp frontier10?(root) do
    f = root["frontier"]

    Record.exact?(f, ~w(epoch state reason fatal)) and Record.counter?(f["epoch"]) and
      case {f["state"], f["reason"], f["fatal"]} do
        {"open", nil, nil} ->
          Enum.all?(root["children"], fn {_, n} -> n["status"] in ~w(running completed) end)

        {state, reason, fatal}
        when state in ~w(draining quiescent) and reason in ~w(approval fatal) ->
          f["epoch"] > 0 and
            if(reason == "approval", do: is_nil(fatal), else: fatal10?(fatal, root)) and
            (state != "quiescent" or
               (Enum.all?(root["children"], fn {_, n} ->
                  n["status"] in ~w(suspended completed failed cancelled)
                end) and
                  Enum.all?(root["tool_batches"], fn {_, b} ->
                    Enum.all?(b["calls"], fn {_, c} ->
                      c["state"] not in ~w(preparing dispatching wrapping)
                    end)
                  end)))

        _ ->
          false
      end
  end

  def fatal10?(fatal, root) do
    not is_nil(fatal["error"]) and ToolEvidence.error?(fatal["error"]) and
      case fatal["kind"] do
        "root" ->
          Record.exact?(fatal, ~w(kind error))

        "node" ->
          Record.exact?(fatal, ~w(kind run_id error)) and
            Map.has_key?(root["children"], fatal["run_id"]) and
            root["children"][fatal["run_id"]]["error"] === fatal["error"]

        "output" ->
          fatal === OutputResolution.veto_failure11(root, root["children"][fatal["run_id"]])

        "batch" ->
          batch = root["tool_batches"][ToolEvidence.key(fatal["run_id"], fatal["request_id"])]

          root["frame_version"] == 11 and Record.exact?(fatal, ~w(kind run_id request_id error)) and
            is_nil(batch["consumption"]) and not is_nil(batch["resolution"]["error"]) and
            batch["resolution"]["error"] === fatal["error"]

        "call" ->
          call =
            root["tool_batches"][ToolEvidence.key(fatal["run_id"], fatal["request_id"])]["calls"][
              fatal["call_id"]
            ]

          Record.exact?(fatal, ~w(kind run_id request_id call_id error)) and
            ((call["state"] == "settled" and call["control"]["retry"] === false and
                call["control"]["error"] === fatal["error"]) or
               (call["state"] in ~w(dispatching blocked) and
                  ToolEvidence.raw_fatal10?(call) and
                  call["raw"]["control"]["error"] === fatal["error"]))

        _ ->
          false
      end
  end

  def active_step_id(%{"frame_version" => 10} = frame) do
    frame["children"]
    |> Enum.filter(fn {_, node} -> node["link"]["kind"] == "step" end)
    |> Enum.max_by(fn {_, node} -> node["link"]["index"] end, fn -> nil end)
    |> case do
      {id, _} -> id
      nil -> nil
    end
  end

  def host_failure11?(root) do
    h = root["flow"]["host_error"]
    marker = root["flow"]["result_omitted"]

    Record.exact?(h, ~w(phase error)) and h["phase"] in ~w(selecting merging) and
      (root["binding"]["kind"] != "map" or h["phase"] == "merging") and
      not is_nil(h["error"]) and ToolEvidence.error?(h["error"]) and
      h["error"]["omitted"] === marker and
      (is_nil(marker) or
         (h["phase"] == "merging" and marker["boundary"] == "output" and
            marker["limit"] === root["binding"]["max_result_bytes"] and
            marker["bytes"] > marker["limit"])) and
      root["flow"]["phase"] == "failed" and
      root["frontier"]["fatal"] === %{"kind" => "root", "error" => h["error"]} and
      if h["phase"] == "selecting",
        do: root["children"] == %{} and root["flow"]["selected"] == [],
        else: terminal_branches11?(root)
  end
end
