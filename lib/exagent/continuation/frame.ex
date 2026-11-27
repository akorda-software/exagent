defmodule ExAgent.Continuation.Frame do
  @moduledoc false
  alias ExAgent.{ExecutionScope, Message, Model, Permissions, Retention, Tool, UsageLimits}

  alias ExAgent.Continuation.{
    Approval,
    Authority,
    GuardrailEvidence,
    HandoffCatalog,
    HandoffJournal,
    MemoryPolicy,
    Outcome,
    OutputResolution,
    PlanProjection,
    Record,
    ScopeLedger,
    ToolEvidence,
    Retry
  }

  alias ExAgent.Coordination.WorkflowBinding
  alias ExAgent.Coordination.Flow.Manifest
  alias ExAgent.Server.Snapshot
  alias ExAgent.Tool.JSON
  require Model

  @fields ~w(frame_version cursor run_id first_new_message_index run_step model_request_id tool_retries output_retries_used tool_return_bytes selected_tools model_data settings limits permissions scope outcomes output_fingerprint)
  @limits [:max_steps, :max_payload_bytes, :max_history_bytes, :tool_timeout]

  def capture(state, config, cursor, children \\ %{}, previous_tools \\ %{}) do
    with {:ok, scope} <- ExecutionScope.export_node(state.execution_scope),
         {:ok, binding} <- Model.continuation_binding(state.model),
         {:ok, model_data} <- dump_model(state.model, config),
         {:ok, selected} <- inventory(Map.values(state.prepared_tools), previous_tools),
         # The run's settings, where its next request starts. A request's own
         # settings (a hook may change them) stay in its request data.
         {:ok, settings} <- JSON.normalize(Map.from_struct(state.base_settings || state.settings)),
         {:ok, limits} <- limits(state),
         {:ok, output_hash} <- output_fingerprint(state.params) do
      frame = %{
        "frame_version" => 3,
        "model_binding" => binding,
        "cursor" => cursor,
        "run_id" => state.run_id,
        "first_new_message_index" => ExAgent.Run.Handoff.origin_index(state),
        "run_step" => state.run_step,
        "model_request_id" => state.model_request_id,
        "tool_retries" => state.tool_retries,
        "output_retries_used" => state.output_retries_used,
        "tool_return_bytes" => state.tool_return_bytes,
        "selected_tools" => selected,
        "model_data" => model_data,
        "settings" => settings,
        "limits" => limits,
        "permissions" => Authority.policy(state.permissions),
        "scope" => scope,
        "outcomes" => %{},
        "output_fingerprint" => if(state.run_step == 0, do: nil, else: output_hash)
      }

      frame =
        frame
        |> HandoffJournal.put(state.handoff_journal)
        |> GuardrailEvidence.put(ExAgent.Run.Handoff.origin_guardrail_policy(state))
        |> MemoryPolicy.put(state)

      if state.parent_run_id do
        with :ok <- validate(frame), do: {:ok, frame}
      else
        with {:ok, tree} <- ExecutionScope.export_tree(state.execution_scope) do
          frame =
            frame
            |> Map.put("scope", tree)
            |> Map.put("children", children)

          with :ok <- validate(frame), do: {:ok, frame}
        end
      end
    end
  rescue
    _ -> {:error, :unrepresentable_continuation_frame}
  end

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
         :ok <- validate(frame) do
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

  # Grammar is independent of the narrower Record10 certificate below. Neither
  # grammar nor command-level quiescence certifies live worker termination.
  def validate(frame, previous \\ nil)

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

  def validate(frame, _) do
    with true <-
           Record.exact?(
             frame,
             fields(frame)
           ) and frame["frame_version"] == 3,
         :ok <- scope_version(frame),
         true <- HandoffJournal.valid?(frame),
         true <- GuardrailEvidence.frame?(frame),
         true <- MemoryPolicy.valid?(frame),
         true <- frame["cursor"] in ~w(request response batch finish),
         true <- Record.text?(frame["run_id"]),
         true <-
           Enum.all?(
             ~w(first_new_message_index run_step output_retries_used),
             &Record.counter?(frame[&1])
           ),
         true <- is_nil(frame["model_request_id"]) or Record.text?(frame["model_request_id"]),
         true <-
           Enum.all?(
             ~w(tool_retries selected_tools settings limits permissions scope outcomes),
             &is_map(frame[&1])
           ),
         true <- Retention.limit?(frame["tool_return_bytes"]),
         true <-
           Enum.all?(frame["tool_retries"], fn {name, count} ->
             Record.text?(name) and Record.counter?(count)
           end),
         true <- Record.counter?(frame["limits"]["output_retries"]),
         true <-
           is_nil(frame["limits"]["max_concurrent_tools"]) or
             Record.positive?(frame["limits"]["max_concurrent_tools"]),
         {:ok, bytes} <- JSON.encode_plain(frame),
         true <- byte_size(Jason.encode!(Map.get(frame, "model_binding"))) <= 4096,
         true <- byte_size(bytes) <= Record.max_bytes() do
      :ok
    else
      _ -> {:error, :invalid_continuation_frame}
    end
  end

  defp fields(%{"frame_version" => 3} = frame),
    do:
      @fields ++
        ["model_binding"] ++
        Enum.filter(
          ~w(children handoff guardrail_policy memory_preload),
          &Map.has_key?(frame, &1)
        )

  defp fields(_), do: @fields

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
      (node["frame"] === previous["children"][id]["frame"] or validate(node["frame"]) == :ok) and
      node_scope_matches?(node["frame"]["scope"], expected_scope) and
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

  defp fatal10?(fatal, root) do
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

  def validate_binding(frame, model) do
    with {:ok, binding} <- Model.continuation_binding(model) do
      if Model.binding_match?(Map.get(frame, "model_binding"), binding),
        do: :ok,
        else: {:error, :continuation_model_binding_changed}
    end
  end

  def load_bound_model(template, frame, config) do
    with :ok <- validate_binding(frame, template),
         {:ok, model} <- load_model(template, frame["model_data"], config),
         :ok <- validate_binding(frame, model),
         do: {:ok, model}
  end

  defp scope_version(%{"frame_version" => 3, "scope" => %{"scope_version" => 1}} = frame) do
    if Map.has_key?(frame, "children"), do: {:error, :invalid_continuation_frame}, else: :ok
  end

  defp scope_version(%{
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

  defp scope_version(_), do: {:error, :invalid_continuation_frame}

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
      validate(child["frame"]) == :ok and
      node_scope_matches?(child["frame"]["scope"], scope, id) and
      ((child["status"] == "completed" and child["frame"]["cursor"] == "finish") or
         (child["status"] != "completed" and is_nil(child["parent_result"]) and
            is_nil(child["result"]) and
            is_nil(child["result_omitted"]) and is_nil(child["outcome"])))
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

  # The caller has checked the frame grammar. A matching snapshot from the
  # previous checked record supplies its decoded history, but every link to
  # the current graph, journal and ledger is still checked below.
  def structural_evidence(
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
         :ok <- graph_evidence(record),
         true <- ToolEvidence.evidence?(record),
         true <- approvals10?(record),
         {:ok, histories} <- certify_nodes(record, root, previous, histories) do
      {:ok, histories}
    else
      _ -> {:error, :invalid_step_evidence}
    end
  rescue
    _ -> {:error, :invalid_step_evidence}
  end

  def structural_evidence(_, _, _), do: {:error, :invalid_step_evidence}

  defp structural_evidence(record) do
    with :ok <- validate(record["execution"]["progress"]["runtime"]),
         {:ok, _} <- structural_evidence(record, nil, %{}) do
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
      if host_failure11?(root) do
        record["execution"]["state"] == "failed" and root["frontier"]["state"] == "quiescent"
      else
        if root["binding"]["failure_policy"] == "fail_fast" and root["flow"]["failures"] != %{} do
          call_fatal_frontier10?(record)
        else
          is_nil(root["frontier"]["fatal"]) and root["frontier"]["reason"] != "fatal"
        end
      end
  end

  defp host_failure11?(root) do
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
            Map.has_key?(root["flow"]["failures"], branch_id11(root, b["run_id"])) or
            record["execution"]["state"] == "failed"
        end)
      end) and
      (record["execution"]["state"] != "failed" or call_fatal_closable10?(record) or
         (host_failure11?(root) and host_closable11?(record)))
  end

  defp branch_failure11?(root, id, node) do
    fatal = root["flow"]["failures"][branch_id11(root, id)]
    is_map(fatal) and fatal10?(fatal, root) and node["error"] === fatal["error"]
  end

  @doc false
  def branch_closable11?(record, branch) do
    root = record["execution"]["progress"]["runtime"]
    fatal = root["flow"]["failures"][branch]

    is_map(fatal) and fatal10?(fatal, root) and branch_drained?(record, branch)
  end

  @doc false
  def branch_drained?(record, branch) do
    execution = record["execution"]
    root = execution["progress"]["runtime"]

    root["frame_version"] in [10, 11] and
      not Enum.any?(execution["effects"], fn {id, effect} ->
        branch_id11(root, effect["intent"]["payload"]["run_id"]) == branch and
          Retry.active_uncertain?(execution, id, effect)
      end) and
      Enum.all?(root["tool_batches"], fn {_, b} ->
        branch_id11(root, b["run_id"]) != branch or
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
            request_data10(record, child["parent_run_id"], child["link"]["parent_request_id"])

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

    true = child["snapshot"]["usage"] === usage10(root["scope"], id)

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
        batch["run_id"] != id or batch_bindings10?(record, batch)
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
    original == journal_id(id, request, "model", request)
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

  def request_data10(record, run, request) do
    Enum.find_value(record["execution"]["effects"], fn {_, effect} ->
      if effect["intent"]["kind"] == "model" and effect["intent"]["call_id"] == request and
           effect["intent"]["payload"]["run_id"] == run,
         do: effect["intent"]["payload"]["request_data"]
    end)
  end

  defp batch_bindings10?(record, batch) do
    data = request_data10(record, batch["run_id"], batch["request_id"])

    # An unoffered name has one budget per batch: zero if 2.x opened it, the
    # default tool budget otherwise.
    unknown =
      for {name, limit} <- batch["limits"],
          is_nil(data["tool_descriptors"][name]),
          uniq: true,
          do: limit["max_retries"]

    Enum.all?(batch["limits"], fn {name, limit} ->
      d = data["tool_descriptors"][name]

      limit["schema_hash"] === data["tools"][name] and
        (is_nil(d) or limit["max_retries"] === d["max_retries"])
    end) and
      Enum.any?(
        [[], [0], [ExAgent.Continuation.ToolEvidence.unknown_tool_retries()]],
        &(&1 === unknown)
      ) and
      Enum.all?(batch["calls"], fn {id, c} ->
        limit =
          record["execution"]["progress"]["runtime"]["children"][batch["run_id"]]["frame"][
            "tool_return_bytes"
          ]

        true =
          Enum.all?([c["result"], c["raw"]["result"]], &(is_nil(&1) or byte_size(&1) <= limit))

        true =
          Enum.all?([c["result"], c["raw"]["result"]], fn bytes ->
            if is_nil(bytes),
              do: true,
              else:
                match?(
                  {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{usage: nil}]}]},
                  Message.from_json(bytes)
                )
          end)

        if is_nil(c["binding"]) do
          true
        else
          b = c["binding"]
          d = data["tool_descriptors"][b["tool_name"]]

          is_map(d) and d["kind"] == "function" and d["requires_deferral"] != true and
            (c["source"]["kind"] not in ~w(effect child) or
               authorized10?(
                 record,
                 batch["run_id"],
                 batch["request_id"],
                 id,
                 b,
                 &recorded_edit?/4
               )) and
            ExAgent.Tool.validate_args(
              %ExAgent.Tool{parameters_json_schema: d["definition"]["parameters"]},
              b["args"]
            ) == {:ok, b["args"]}
        end
      end)
  end

  def permission10(record, run, request, %{"tool_name" => name, "args" => args}) do
    matches = Enum.map(policies10(record, run), &Permissions.match_rule(&1, name, args))
    descriptor = request_data10(record, run, request)["tool_descriptors"][name]
    Permissions.intersect(matches, descriptor["requires_approval"] == true)
  end

  def authorized10?(record, run, request, id, binding),
    do: authorized10?(record, run, request, id, binding, &Permissions.permits_edit?/4)

  defp authorized10?(record, run, request, id, binding, permits_edit?) do
    case permission10(record, run, request, binding) do
      {:allow, _} ->
        true

      {:deny, _} ->
        false

      {:ask, _} ->
        key = journal_id(run, request, "approval", id)
        approval = record["execution"]["progress"]["approvals"][key]

        Approval.approved?(approval) and
          Map.take(approval, ~w(tool_name args schema_hash)) ===
            Map.take(binding, ~w(tool_name args schema_hash)) and
          (not Approval.edited?(approval) or
             Enum.all?(policies10(record, run), fn permissions ->
               permits_edit?.(
                 permissions,
                 binding["tool_name"],
                 binding["args"],
                 Approval.approved_args(approval)
               )
             end))
    end
  end

  defp recorded_edit?(permissions, name, original, edited) do
    if Permissions.comparators?(permissions) do
      Permissions.permits_edit?(permissions, name, original, edited)
    else
      legacy_recorded_edit?(permissions, name, original, edited)
    end
  end

  # A certified dispatch already persisted on an older reader may have
  # crossed two ask rules. Keep the historical evidence readable.
  defp legacy_recorded_edit?(permissions, name, original, edited) do
    case Permissions.decide(permissions, name, edited) do
      :allow -> true
      :ask -> Permissions.decide(permissions, name, original) == :ask
      :deny -> false
    end
  end

  defp policies10(record, run) do
    record["execution"]["progress"]["runtime"]["authority"][run]["policies"]
    |> Enum.map(&Authority.policy_load/1)
  end

  # Frame 3 stores the local policy on each node. Frame 10/11 certify the
  # effective intersection on the leaf's authority record.
  defp approval_policies(%{"record_version" => 2} = record, run), do: policies10(record, run)

  defp approval_policies(record, run) do
    root = record["execution"]["progress"]["runtime"]
    approval_policies3(root, run)
  end

  defp approval_policies3(%{"run_id" => run} = root, run),
    do: [Authority.policy_load(root["permissions"])]

  defp approval_policies3(root, run) do
    child = root["children"][run]

    [
      Authority.policy_load(child["frame"]["permissions"])
      | approval_policies3(root, child["parent_run_id"])
    ]
  end

  def check_approval_edit(
        %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => version}}}} =
          record,
        approval,
        args
      )
      when version in [3, 10, 11] do
    name = approval["tool_name"]
    original = approval["args"]

    Enum.reduce_while(approval_policies(record, approval["run_id"]), :ok, fn policy, :ok ->
      {action, rule} = match = Permissions.match_rule(policy, name, args)

      if action != :deny and match === Permissions.match_rule(policy, name, original) do
        {:cont, :ok}
      else
        {:halt, {:error, {:permission_rule_changed, %{permission_rule: rule}}}}
      end
    end)
  end

  def check_approval_edit(_record, _approval, _args), do: :ok

  # The batch and the approval keep the original prepared binding. Only the
  # dispatch intent and the callable take the separately approved arguments.
  def reviewed_args10(record, run, request, id) do
    if approvals = record["execution"]["progress"]["approvals"] do
      approval = approvals[journal_id(run, request, "approval", id)]
      if Approval.edited?(approval), do: Approval.approved_args(approval)
    end
  end

  def dispatch_binding10(record, run, request, id, binding) do
    case reviewed_args10(record, run, request, id) do
      nil -> binding
      args -> %{binding | "args" => args}
    end
  end

  def plan_limits10(
        record,
        %{"tool_name" => "write_todos", "run_id" => run, "call_id" => call} = a
      ) do
    Enum.find_value(record["execution"]["progress"]["runtime"]["tool_batches"], fn {_, batch} ->
      request = batch["request_id"]

      if batch["run_id"] == run and journal_id(run, request, "approval", call) == a["id"] do
        case request_data10(record, run, request)["plan_projection"]["policy"] do
          %{"allow_edit" => true} = policy -> policy
          _ -> nil
        end
      end
    end)
  end

  def plan_limits10(_, _), do: nil

  def valid_plan_edit10?(record, approval, %{"items" => items} = args) when map_size(args) == 1 do
    with %{"max_items" => n, "max_bytes" => b} <- plan_limits10(record, approval) do
      limit =
        node(record["execution"]["progress"]["runtime"], approval["run_id"])["limits"][
          "max_payload_bytes"
        ]

      ExAgent.Plan.valid?(%ExAgent.Plan{max_items: n, max_bytes: b}, items) and
        is_integer(limit) and Retention.bytes(args) <= limit
    else
      _ -> false
    end
  end

  def valid_plan_edit10?(_, _, _), do: false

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

  defp approvals10?(record) do
    root = record["execution"]["progress"]["runtime"]
    approvals = Map.get(record["execution"]["progress"], "approvals", %{})

    Enum.all?(approvals, fn {id, a} ->
      a["requested_revision"] <= record["revision"] and
        (not Approval.edited?(a) or valid_plan_edit10?(record, a, Approval.approved_args(a))) and
        Enum.any?(record["receipts"], fn {_, receipt} ->
          receipt["operation"] == "pause" and receipt["revision"] == a["requested_revision"]
        end) and
        Enum.any?(root["tool_batches"], fn {_, batch} ->
          c = batch["calls"][a["call_id"]]

          approval_binding?(record, batch, id, a) and c["binding"]["args"] === a["args"] and
            (is_nil(a["permission_rule"]) or
               permission10(record, batch["run_id"], batch["request_id"], c["binding"]) ===
                 {:ask, a["permission_rule"]}) and
            (c["state"] in ~w(approval blocked) or ExAgent.Continuation.Approval.approved?(a) or
               (ExAgent.Continuation.Approval.denied?(a) and c["state"] == "settled" and
                  c["source"]["reason"] == "reviewer_denied"))
        end)
    end) and
      (record["execution"]["state"] != "pending" or
         Enum.all?(root["tool_batches"], fn {_, b} ->
           Enum.all?(b["calls"], fn {id, c} ->
             c["state"] != "approval" or
               Map.has_key?(approvals, journal_id(b["run_id"], b["request_id"], "approval", id))
           end)
         end))
  end

  defp approval_binding?(record, batch, id, approval) do
    root = record["execution"]["progress"]["runtime"]
    child = root["children"][batch["run_id"]]

    approval["run_id"] == batch["run_id"] and
      id == journal_id(batch["run_id"], batch["request_id"], "approval", approval["call_id"]) and
      approval["definition"] === child["definition"] and
      approval["policy"] === child["policy"] and
      is_binary(approval["schema_hash"]) and
      approval["schema_hash"] === child["frame"]["selected_tools"][approval["tool_name"]] and
      approval["schema_hash"] === batch["limits"][approval["tool_name"]]["schema_hash"] and
      Enum.any?(ToolEvidence.calls(record, batch), fn call ->
        call.tool_call_id == approval["call_id"] and call.tool_name == approval["tool_name"]
      end)
  end

  defp node_scope_matches?(own, scope, id) do
    with {:ok, expected} <- ScopeLedger.node_data(scope, id) do
      node_scope_matches?(own, expected)
    else
      _ -> false
    end
  end

  defp node_scope_matches?(own, expected) do
    Map.delete(own, "operations") === Map.delete(expected, "operations") and
      MapSet.new(own["operations"]) == MapSet.new(expected["operations"]) and
      length(own["operations"]) == length(expected["operations"])
  end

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
    child = record["execution"]["progress"]["runtime"]["children"][id]

    execution =
      record["execution"]
      |> Map.merge(Map.take(child, ~w(definition policy model_ref)))
      |> Map.put("run_id", id)
      |> Map.put("state", if(child["status"] == "completed", do: "completed", else: "ready"))
      |> put_in(["progress", "runtime"], child["frame"])

    %{record | "execution" => execution, "snapshot" => child["snapshot"]}
    |> Map.put(:trusted_tree_record, record)
  end

  def node_transition(previous, current, id) do
    with %{"children" => old} <- previous,
         %{"children" => children} <- current,
         true <- id != current["run_id"] and Map.has_key?(children, id),
         :ok <- validate(current),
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

  def validate_child_binding(
        %{
          "execution" => %{
            "progress" => %{"runtime" => %{"frame_version" => durable_version} = root}
          }
        } = record,
        id
      )
      when durable_version in [10, 11] do
    if Map.has_key?(root["children"], id),
      do: structural_evidence(record),
      else: {:error, :invalid_composition_node}
  end

  def validate_child_binding(record, id) do
    runtime = record["execution"]["progress"]["runtime"]
    child = runtime["children"][id]
    parent_id = child["parent_run_id"]
    parent = node(runtime, parent_id)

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

  def restore_scope(scope, %{"scope" => %{"scope_version" => 2} = data}),
    do: ExecutionScope.restore_tree(scope, data)

  def export_scope(scope, %{"scope" => %{"scope_version" => 2}}),
    do: ExecutionScope.export_tree(scope)

  defp position_scope(%{"scope" => %{"scope_version" => 1} = data}),
    do: {:ok, %{requests: data["requests"], batches: data["batches"]}}

  defp position_scope(%{"scope" => %{"scope_version" => 2} = data, "run_id" => run_id}),
    do: ScopeLedger.node_position(data, run_id)

  def restore(_, %{"record_version" => 2}, _),
    do: {:error, :structural_root_requires_definition}

  def restore(state, record, config) do
    restore_node(state, record, config)
  end

  # The agent Record2 guard above remains intact. This entry validates the parent
  # record before projecting a leaf; it never changes the persisted record format.
  def restore_composition_node(state, record, config, id) do
    with :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         %{"frame_version" => version} when version in [10, 11] <-
           record["execution"]["progress"]["runtime"],
         :ok <- validate_child_data(record, id),
         :ok <- PlanProjection.check_restore(state, record, id) do
      restore_node(state, child_record(record, id), config)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_composition_node}
    end
  end

  defp restore_node(state, record, config) do
    frame = record["execution"]["progress"]["runtime"]

    with :ok <- validate(frame),
         permission_floor = Authority.policy_load(frame["permissions"]),
         {:ok, guardrail_policy} <- restore_guardrail_policy(state, record, config, frame),
         {:ok, memory_policy} <- MemoryPolicy.verify(state.agent, frame),
         :ok <- restore_graph(record, frame),
         :ok <- children_valid(record, frame),
         :ok <- outcomes_valid(frame),
         true <- frame["run_id"] == record["execution"]["run_id"],
         {:ok, handoff_catalog} <- HandoffCatalog.verify(state.agent, config, frame["handoff"]),
         true <-
           Enum.all?(
             [:definition, :policy, :model_ref],
             &(config[&1] == record["execution"][Atom.to_string(&1)])
           ),
         {:ok, snapshot} <-
           Record.snapshot(record["snapshot"], {config.store.namespace, :agent, config.id}),
         {:ok, messages} <- Snapshot.messages(snapshot),
         :ok <- executable(messages),
         :ok <- restore_position(record, frame, messages),
         :ok <- validate_current_call_ids(frame, messages),
         state = %{
           state
           | messages: messages,
             run_id: frame["run_id"],
             root_run_id: frame["run_id"],
             continuation_guardrail_policy: guardrail_policy,
             continuation_memory_policy: memory_policy,
             first_new_message_index: frame["first_new_message_index"]
         },
         {:ok, state} <- HandoffJournal.restore(state, frame, record, config, handoff_catalog),
         {:ok, model} <- load_bound_model(state.agent.model, frame, config),
         :ok <- HandoffJournal.check_model(state, model),
         declared = state.agent.tools ++ ExAgent.Handoff.tools(state.agent.handoffs),
         {:ok, tools} <- restore_tools(declared, frame["selected_tools"], config),
         {:ok, working_data} <-
           ExAgent.WorkingData.restore(state.capabilities, record, frame["run_id"], messages),
         {:ok, usage_limits} <- restore_limits(state.usage_limits, frame["limits"]["usage"]) do
      state =
        Enum.reduce(@limits, state, fn key, acc ->
          Map.put(acc, key, minimum(Map.fetch!(state, key), frame["limits"][Atom.to_string(key)]))
        end)

      state = %{
        state
        | max_concurrent_tools:
            state.max_concurrent_tools || frame["limits"]["max_concurrent_tools"]
      }

      settings =
        Map.new(Map.keys(Map.from_struct(state.settings)), fn key ->
          value =
            if key == :timeout and
                 get_in(record, [
                   :trusted_tree_record,
                   "execution",
                   "progress",
                   "runtime",
                   "frame_version"
                 ]) in [10, 11] do
              state.settings.timeout
            else
              Map.fetch!(frame["settings"], Atom.to_string(key))
            end

          {key, value}
        end)

      state = %{
        state
        | model: model,
          restored_working_data: working_data,
          run_step: frame["run_step"],
          model_request_id: frame["model_request_id"],
          tool_retries: frame["tool_retries"],
          output_retries_used: frame["output_retries_used"],
          tool_return_bytes:
            if(
              get_in(record, [
                :trusted_tree_record,
                "execution",
                "progress",
                "runtime",
                "frame_version"
              ]) in [10, 11],
              do: min(frame["tool_return_bytes"], state.max_payload_bytes),
              else: frame["tool_return_bytes"]
            ),
          usage_limits: usage_limits,
          usage: Snapshot.usage_struct(snapshot),
          settings: struct!(ExAgent.ModelSettings, settings),
          base_settings: struct!(ExAgent.ModelSettings, settings),
          prepared_tools: tools,
          continuation_retry: Retry.model_plan(record["execution"], frame)
      }

      state = %{
        state
        | agent: %{
            state.agent
            | output_retries: min(state.agent.output_retries, frame["limits"]["output_retries"])
          }
      }

      {:ok, state, frame, permission_floor}
    else
      false -> {:error, :continuation_definition_changed}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :invalid_continuation_frame}
  end

  defp restore_guardrail_policy(_state, %{trusted_tree_record: _}, _config, _frame),
    do: {:ok, nil}

  defp restore_guardrail_policy(state, _record, config, frame),
    do: GuardrailEvidence.verify(state.guardrails, config.policy, frame)

  defp validate_current_call_ids(%{"cursor" => cursor}, messages)
       when cursor in ["response", "batch"],
       do: messages |> List.last() |> Message.Response.validate_tool_call_ids()

  defp validate_current_call_ids(_, _), do: :ok

  defp restore_graph(
         %{
           trusted_tree_record:
             %{
               "execution" => %{
                 "progress" => %{"runtime" => %{"frame_version" => durable_version}}
               }
             } = original
         },
         _
       )
       when durable_version in [10, 11], do: structural_evidence(original)

  defp restore_graph(record, _),
    do: graph_evidence(Map.get(record, :trusted_tree_record, record))

  # Leaf projections are private rehydration inputs, never independently valid
  # Record10 authorities. Check them against the fully certified original tree.
  defp restore_position(
         %{
           trusted_tree_record:
             %{
               "execution" => %{
                 "progress" => %{"runtime" => %{"frame_version" => durable_version} = root}
               }
             } = original
         } = view,
         leaf,
         messages
       )
       when durable_version in [10, 11] do
    node = root["children"][leaf["run_id"]]

    with true <- leaf === node["frame"] and view["snapshot"] === node["snapshot"],
         {:ok, ^messages} <- Message.from_json(node["snapshot"]["message_history"]),
         :ok <- structural_evidence(original),
         do: :ok
  end

  defp restore_position(record, frame, messages) do
    with :ok <- position_consistent(record, frame, messages),
         do: outcomes_consistent(record, frame, messages)
  end

  defp children_valid(record, %{"children" => children}) do
    Enum.reduce_while(children, :ok, fn {id, _}, :ok ->
      case validate_child_data(record, id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp children_valid(_, _), do: :ok

  defp tree_runtime(record) do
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

  defp journal_id(run, request, kind, call) do
    {:ok, hash} = Record.digest([run, request, kind, call])
    kind <> "-" <> hash
  end

  defp validate_child_data(record, id) do
    child_record = child_record(record, id)
    frame = child_record["execution"]["progress"]["runtime"]
    [namespace, "agent", key] = record["key"]
    child = record["execution"]["progress"]["runtime"]["children"][id]

    with true <- is_nil(child["result_omitted"]),
         :ok <- validate_child_binding(record, id),
         {:ok, snapshot} <- Record.snapshot(child_record["snapshot"], {namespace, :agent, key}),
         {:ok, messages} <- Snapshot.messages(snapshot),
         :ok <- executable(messages),
         :ok <- restore_position(child_record, frame, messages) do
      :ok
    else
      false -> {:error, :omitted_payload_history}
      {:error, _} = error -> error
    end
  end

  def inventory(tools, previous \\ %{}) do
    Enum.reduce_while(tools, {:ok, %{}}, fn tool, {:ok, acc} ->
      case fingerprint(tool, previous[tool.name]) do
        {:ok, hash} -> {:cont, {:ok, Map.put(acc, tool.name, hash)}}
        error -> {:halt, error}
      end
    end)
  end

  def output_fingerprint(params) do
    with {:ok, descriptor} <- output_descriptor(params), do: Record.digest(descriptor)
  end

  # Legacy single-output fingerprints are part of published checkpoints.
  # Unions persist ordered branch identities without persisting Elixir modules.
  # Unions, text and output functions use the named descriptor; an output
  # function's branch is "function", so swapping it for a plain output of the
  # same schema changes the fingerprint.
  def output_descriptor(
        %{output_mode: :tool, output_tools: [_ | _] = tools, allow_text_output: text} = params
      ) do
    functions = Map.get(params, :output_functions, [])
    maps = Map.get(params, :json_output_tools, [])

    if length(tools) > 1 or text == true or functions != [] or maps != [] do
      with {:ok, hashes} <- inventory(tools) do
        {:ok,
         %{
           "version" => 2,
           "mode" => "tool",
           "allow_text" => text,
           "outputs" =>
             Enum.map(tools, fn tool ->
               %{
                 "kind" => output_kind(tool.name in maps, tool.name in functions),
                 "name" => tool.name,
                 "fingerprint" => Map.fetch!(hashes, tool.name)
               }
             end)
         }}
      end
    else
      legacy_output_descriptor(params)
    end
  end

  def output_descriptor(%{output_object: %{module: nil}} = params) do
    with {:ok, descriptor} <- legacy_output_descriptor(params),
         do: {:ok, Map.put(descriptor, "representation", "json_schema")}
  end

  def output_descriptor(params), do: legacy_output_descriptor(params)

  defp output_kind(true, true), do: "json_function"
  defp output_kind(true, false), do: "json_tool"
  defp output_kind(false, true), do: "function"
  defp output_kind(false, false), do: "tool"

  defp legacy_output_descriptor(params),
    do:
      JSON.normalize(%{
        "mode" => Atom.to_string(params.output_mode),
        "allow_text" => params.allow_text_output,
        "object" =>
          if(is_map(params.output_object),
            do: Map.drop(params.output_object, [:module, "module"]),
            else: params.output_object
          ),
        "tools" => Enum.map(params.output_tools, &Tool.definition/1)
      })

  def validate_output(nil, _), do: :ok

  def validate_output(%{"output_fingerprint" => nil, "run_step" => 0} = frame, _) do
    case position_scope(frame) do
      {:ok, %{requests: 0}} -> :ok
      _ -> {:error, :continuation_output_changed}
    end
  end

  def validate_output(frame, params) do
    if output_fingerprint(params) == {:ok, frame["output_fingerprint"]},
      do: :ok,
      else: {:error, :continuation_output_changed}
  end

  def put_outcome(frame, run_id, part),
    do: put_node(frame, run_id, put_outcome(node(frame, run_id), part))

  def put_outcome(frame, part),
    do:
      put_in(
        frame,
        ["outcomes", part.tool_call_id],
        Message.to_json([%Message.Request{parts: [part]}])
      )

  def outcomes(frame) do
    Map.new(frame["outcomes"], fn {id, bytes} ->
      {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{tool_call_id: ^id} = part]}]} =
        Message.from_json(bytes)

      :ok = executable([%Message.Request{parts: [part]}])
      {id, part}
    end)
  end

  def outcome(frame, id) do
    with %Message.Part.ToolReturn{} = part <- outcome_evidence(frame, id),
         :ok <- executable([%Message.Request{parts: [part]}]),
         do: part
  end

  # An omission can prove the effect even though its return cannot be replayed.
  def outcome_evidence(frame, id) do
    case frame["outcomes"][id] do
      nil ->
        nil

      bytes ->
        case Message.from_json(bytes) do
          {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{tool_call_id: ^id} = part]}]} ->
            part

          {:error, _} = error ->
            error

          _ ->
            {:error, :invalid_continuation_frame}
        end
    end
  end

  defp outcomes_valid(frame) do
    Enum.reduce_while(frame["outcomes"], :ok, fn {id, _}, :ok ->
      case outcome(frame, id) do
        %Message.Part.ToolReturn{} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp outcomes_consistent(record, %{"cursor" => "batch"} = frame, messages) do
    case List.last(messages) do
      %Message.Response{} = response ->
        Enum.reduce_while(Message.Response.tool_calls(response), :ok, fn call, :ok ->
          {:ok, digest} =
            Record.digest([frame["run_id"], frame["model_request_id"], "tool", call.tool_call_id])

          effect =
            record["execution"]["effects"][
              Retry.active_id(record["execution"], "tool-" <> digest)
            ]

          bytes = frame["outcomes"][call.tool_call_id]

          tree = tree_runtime(record)

          delegated =
            child_for(tree, frame["run_id"], frame["model_request_id"], call.tool_call_id)

          cond do
            match?({_, %{"outcome" => outcome}} when not is_nil(outcome), delegated) and
                is_nil(bytes) ->
              {:halt, {:error, :continuation_outcome_unavailable}}

            # An open deferral is confirmed without a return until it is supplied.
            effect && effect["state"] == "confirmed" && is_nil(bytes) &&
                not (record["execution"]["state"] == "pending" and
                       ExAgent.Continuation.Deferral.deferred?(effect) and
                         effect["outcome"]["status"] == "deferred") ->
              {:halt, {:error, :continuation_outcome_unavailable}}

            bytes &&
                not (journal_matches?(effect, call, bytes, frame, record) or
                         delegation_matches?(record, frame, call, bytes)) ->
              {:halt, {:error, :continuation_outcome_mismatch}}

            true ->
              {:cont, :ok}
          end
        end)

      _ ->
        {:error, :invalid_continuation_frame}
    end
  end

  defp outcomes_consistent(_, _, _), do: :ok

  defp position_consistent(record, frame, messages) do
    {:ok, scope} = position_scope(frame)
    effects = record["execution"]["effects"]
    model_id = frame["model_request_id"]
    {:ok, digest} = Record.digest([frame["run_id"], model_id, "model", model_id])

    model_effect =
      if Retry.model_plan(record["execution"], frame), do: nil, else: effects["model-" <> digest]

    calls =
      case List.last(messages) do
        %Message.Response{} = r -> Message.Response.tool_calls(r)
        _ -> []
      end

    open = open_calls(messages)
    model_ok = model_effect && model_matches?(model_effect, frame, messages)

    cursor_ok =
      case frame["cursor"] do
        "request" ->
          open == [] and frame["outcomes"] == %{} and is_nil(model_effect) and
            not Map.has_key?(scope.batches, model_id)

        "response" ->
          match?(%Message.Response{}, List.last(messages)) and open === calls and
            frame["outcomes"] == %{} and model_ok and
            not Map.has_key?(scope.batches, model_id)

        "batch" ->
          calls != [] and open === calls and model_ok and
            scope.batches[model_id] === length(calls) and
            Enum.all?(Map.keys(frame["outcomes"]), fn id ->
              Enum.any?(calls, &(&1.tool_call_id == id))
            end)

        "finish" ->
          record["execution"]["state"] == "completed" and open == []
      end

    if cursor_ok and frame["first_new_message_index"] <= length(messages) and
         scope.requests === frame["run_step"] and
         approvals_position?(record, frame, calls),
       do: :ok,
       else: {:error, :invalid_continuation_position}
  rescue
    _ -> {:error, :invalid_continuation_position}
  end

  defp model_matches?(effect, frame, messages) do
    data = effect["outcome"]["data"]
    payload = effect["intent"]["payload"]
    response = List.last(messages)

    effect["state"] == "confirmed" and effect["outcome"]["status"] == "succeeded" and
      Outcome.model_valid?(data) and data["state_available"] and
      payload["run_id"] == frame["run_id"] and payload["step"] === frame["run_step"] and
      payload["history_index"] === length(messages) - 1 and
      Outcome.hash(Message.to_json([response])) == {:ok, data["response_hash"]} and
      Record.digest(frame["model_data"]) == {:ok, data["model_state_hash"]}
  end

  defp approvals_position?(record, frame, calls) do
    approvals = Map.get(record["execution"]["progress"], "approvals", %{})

    Enum.all?(approvals, fn {approval_id, approval} ->
      if approval["run_id"] == frame["run_id"] and Approval.decided?(approval) do
        request =
          Enum.find_value(record["execution"]["effects"], fn {_, effect} ->
            id = effect["intent"]["call_id"]
            {:ok, hash} = Record.digest([frame["run_id"], id, "approval", approval["call_id"]])
            if effect["intent"]["kind"] == "model" and approval_id == "approval-" <> hash, do: id
          end)

        if request do
          {:ok, hash} = Record.digest([frame["run_id"], request, "tool", approval["call_id"]])

          case record["execution"]["effects"][
                 Retry.active_id(record["execution"], "tool-" <> hash)
               ] do
            %{"state" => "confirmed"} ->
              true

            _ ->
              tree = tree_runtime(record)

              confirmed_child? =
                case child_for(tree, frame["run_id"], request, approval["call_id"]) do
                  {_, %{"status" => "completed", "outcome" => %{"data" => data}}} ->
                    Outcome.valid?(data)

                  _ ->
                    false
                end

              confirmed_child? or
                (frame["cursor"] == "batch" and frame["model_request_id"] == request and
                   Enum.any?(
                     calls,
                     &(&1.tool_call_id == approval["call_id"] and
                         &1.tool_name == approval["tool_name"])
                   ))
          end
        else
          false
        end
      else
        true
      end
    end)
  end

  defp journal_matches?(%{"state" => "confirmed"} = effect, call, bytes, frame, record) do
    # Evidence remains verifiable when retention forbids executing these bytes.
    {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{} = part]}]} =
      Message.from_json(bytes)

    payload = effect["intent"]["payload"]
    data = effect["outcome"]["data"]
    {:ok, call_hash} = Outcome.call_hash(call)

    {:ok, approval_hash} =
      Record.digest([frame["run_id"], frame["model_request_id"], "approval", call.tool_call_id])

    approval =
      get_in(record, ["execution", "progress", "approvals", "approval-" <> approval_hash])

    base =
      match?(%Message.Part.ToolReturn{}, part) and effect["intent"]["kind"] == "tool" and
        effect["intent"]["call_id"] === call.tool_call_id and
        payload["tool_name"] === call.tool_name and
        payload["call_hash"] === call_hash and
        payload["schema_hash"] === frame["selected_tools"][call.tool_name] and
        part.tool_name === call.tool_name and
        effect["outcome"]["status"] === Atom.to_string(part.status) and
        (Outcome.valid?(data) or Outcome.supplied?(data)) and
        Outcome.hash(bytes) == {:ok, data["result_hash"]}

    case payload["phase"] do
      "pre_dispatch" ->
        base and part.status in [:validation_error, :denied, :not_executed, :unknown]

      # Reviewed calls dispatch the approved arguments: the model's, or an
      # edit's exact bytes. A denied call never has a dispatch intent.
      "dispatch" ->
        base and is_map(payload["args"]) and
          (is_nil(approval) or
             (Approval.approved?(approval) and
                Record.digest(payload["args"]) == Record.digest(Approval.approved_args(approval))))

      _ ->
        false
    end
  end

  defp journal_matches?(_, _, _, _, _), do: false

  defp delegation_matches?(record, frame, call, bytes) do
    runtime = tree_runtime(record)

    case child_for(runtime, frame["run_id"], frame["model_request_id"], call.tool_call_id) do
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

  @doc false
  def open_batch?(messages), do: open_calls(messages) != []

  defp open_calls(messages) do
    Enum.reduce(messages, [], fn
      %Message.Response{} = response, open ->
        open ++ Message.Response.tool_calls(response)

      %Message.Request{parts: parts}, open ->
        Enum.reduce(parts, open, fn
          %module{tool_call_id: id}, pending
          when module in [Message.Part.ToolReturn, Message.Part.Retry] and not is_nil(id) ->
            case Enum.split_while(pending, &(&1.tool_call_id != id)) do
              {before, [_ | rest]} -> before ++ rest
              _ -> raise ArgumentError, "unpaired tool result"
            end

          _, pending ->
            pending
        end)
    end)
  end

  defp executable(messages),
    do: if(Retention.executable?(messages), do: :ok, else: {:error, :omitted_payload_history})

  def fingerprint(tool, previous \\ nil) do
    with {:ok, data} <- fingerprint_data(tool, previous), do: Record.digest(data)
  end

  def fingerprint_matches?(tool, hash), do: fingerprint(tool, hash) == {:ok, hash}

  def fingerprint_data(tool, previous \\ nil) do
    with {:ok, _tool, data} <- fingerprint_contract(tool, previous), do: {:ok, data}
  end

  defp fingerprint_contract(tool, previous) do
    # A discovery written before MCP imported outputSchema bound the old
    # text/image projection. Restore that callable only for an exact match to
    # its descriptor, including the host identity, remote name and arguments.
    with true <- is_binary(previous),
         %Tool{} = legacy <- ExAgent.MCP.Protocol.legacy_result_tool(tool),
         {:ok, legacy, data} <- tool_contract(legacy, previous),
         {:ok, ^previous} <- Record.digest(data) do
      {:ok, legacy, data}
    else
      _ -> tool_contract(tool, previous)
    end
  end

  defp tool_contract(tool, previous) do
    with {:ok, delegation} <- ExAgent.Continuation.Delegation.descriptor_data(tool.delegation),
         {:ok, binding} <- execution_binding(tool.execution_binding) do
      data = %{
        "definition" => Tool.definition(tool),
        "kind" => Atom.to_string(tool.kind),
        "takes_ctx" => tool.takes_ctx,
        "max_retries" => tool.max_retries
      }

      data = if delegation, do: Map.put(data, "delegation", delegation), else: data
      data = if tool.requires_approval, do: Map.put(data, "requires_approval", true), else: data
      data = if tool.requires_deferral, do: Map.put(data, "requires_deferral", true), else: data
      data = if binding, do: Map.put(data, "execution_binding", binding), else: data

      data =
        if tool.result_mode == :multimodal,
          do: Map.put(data, "result_mode", "multimodal"),
          else: data

      with {:ok, base} <- JSON.normalize(data),
           {:ok, schema} <- JSON.normalize(tool.result_schema) do
        data = Map.put(base, "result_schema", schema)

        # A saved descriptor without effect controls retains write semantics,
        # even if the live inventory now classifies that tool as a read.
        cond do
          is_binary(previous) and Record.digest(base) == {:ok, previous} ->
            {:ok, %{tool | effect: :write, reconcile: nil}, base}

          is_binary(previous) and Record.digest(data) == {:ok, previous} ->
            {:ok, %{tool | effect: :write, reconcile: nil}, data}

          true ->
            {:ok, tool, Map.merge(data, ToolEvidence.controls(tool))}
        end
      end
    end
  end

  defp execution_binding(nil), do: {:ok, nil}
  defp execution_binding(:unbound), do: {:error, :tool_continuation_binding_required}

  defp execution_binding(data) do
    if Tool.valid_execution_binding?(data),
      do: {:ok, data},
      else: {:error, :invalid_tool_continuation_binding}
  end

  def dump_model(model, %{model_codec: %{dump: dump}}) when is_function(dump, 1) do
    case dump.(model) do
      {:ok, data} -> JSON.normalize(data)
      {:error, _} = error -> error
      _ -> model_dump_error(model)
    end
  catch
    _, _ -> model_dump_error(model)
  end

  def dump_model(_, _), do: {:error, :model_checkpoint_codec_required}

  defp model_dump_error(%ExAgent.Models.Fallback{}),
    do: {:error, {:model_state_not_persistable, ExAgent.Models.Fallback}}

  defp model_dump_error(_), do: {:error, :model_state_not_persistable}

  def aborted(model, run_id, config) do
    with {:ok, binding} <- Model.continuation_binding(model),
         {:ok, data} <- dump_model(model, config),
         true <- Record.text?(run_id) do
      {:ok,
       %{
         "abort_frame_version" => 2,
         "run_id" => run_id,
         "model_data" => data,
         "model_binding" => binding
       }}
    else
      false -> {:error, :invalid_abort_frame}
      {:error, _} = error -> error
    end
  end

  def model_from_record(%ExAgent{model: template} = agent, record, config),
    do: restore_record_model(template, record, config, agent)

  def model_from_record(template, record, config),
    do: restore_record_model(template, record, config, nil)

  defp restore_record_model(
         template,
         %{
           "execution" => %{
             "state" => "cancelled",
             "effects" => effects,
             "progress" => %{"runtime" => %{"abort_frame_version" => version} = frame}
           }
         } = record,
         config,
         _agent
       )
       when map_size(effects) == 0 and version == 2 do
    with true <- valid_abort?(frame),
         true <- frame["run_id"] === record["execution"]["run_id"],
         true <-
           Enum.all?(
             [:definition, :policy, :model_ref],
             &(config[&1] == record["execution"][Atom.to_string(&1)])
           ),
         {:ok, model} <- load_bound_model(template, frame, config) do
      {:ok, model}
    else
      false -> {:error, :invalid_abort_frame}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :invalid_abort_frame}
  end

  defp restore_record_model(template, record, config, agent) do
    frame = record["execution"]["progress"]["runtime"]

    with :ok <- validate(frame),
         :ok <- graph_evidence(record),
         :ok <- check_active_policies(agent, config, record, frame),
         true <-
           Enum.all?(
             [:definition, :policy, :model_ref],
             &(config[&1] == record["execution"][Atom.to_string(&1)])
           ),
         source = frame["handoff"]["origin_model"] || frame,
         {:ok, model} <- load_bound_model(template, source, config),
         :ok <-
           if(frame["handoff"], do: HandoffCatalog.validate_model(template, model), else: :ok) do
      {:ok, model}
    else
      false -> {:error, :continuation_definition_changed}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :model_state_not_restorable}
  end

  defp check_active_policies(%ExAgent{} = agent, config, record, frame) do
    if record["execution"]["state"] in ~w(ready pending claimed uncertain) do
      rules = ExAgent.Run.Capabilities.guardrails!(agent.capabilities)

      with {:ok, _} <- GuardrailEvidence.verify(rules, config.policy, frame),
           {:ok, _} <- MemoryPolicy.verify(agent, frame),
           do: HandoffJournal.check_server_catalog(agent, config, frame)
    else
      :ok
    end
  end

  defp check_active_policies(_, _, _, _), do: :ok

  defp load_model(model, data, %{model_codec: %{load: load}}) when is_function(load, 2) do
    case load.(model, data) do
      {:ok, %_{} = restored} -> {:ok, restored}
      _ -> {:error, :model_state_not_restorable}
    end
  catch
    _, _ -> {:error, :model_state_not_restorable}
  end

  defp load_model(_, _, _), do: {:error, :model_checkpoint_codec_required}

  def valid_abort?(frame) do
    fields = ~w(abort_frame_version run_id model_data model_binding)

    frame["abort_frame_version"] == 2 and Record.exact?(frame, fields) and
      byte_size(Jason.encode!(Map.get(frame, "model_binding"))) <= 4096
  rescue
    _ -> false
  end

  def delegation_tool(tools, call, config) do
    with {:ok, restored} <-
           restore_tools(tools, %{call["tool_name"] => call["schema_hash"]}, config),
         do: {:ok, restored[call["tool_name"]]}
  end

  defp restore_tools(tools, selected, config) do
    with {:ok, tools} <- index_tool_names(tools),
         {:ok, available} <- rehydrate_tool_inventory(tools, selected, config[:rehydrate_tools]) do
      Enum.reduce_while(selected, {:ok, %{}}, fn {name, hash}, {:ok, acc} ->
        with %Tool{} = tool <- available[name],
             {:ok, tool, data} <- fingerprint_contract(tool, hash),
             {:ok, ^hash} <- Record.digest(data),
             {:ok, tool} <- Tool.prepare(tool),
             {:invocation, :ok} <- {:invocation, Tool.validate_invocation(tool)} do
          {:cont, {:ok, Map.put(acc, name, tool)}}
        else
          {:invocation, {:error, _} = error} -> {:halt, error}
          _ -> {:halt, {:error, :continuation_tools_changed}}
        end
      end)
    end
  end

  defp rehydrate_tool_inventory(tools, _, nil), do: {:ok, tools}

  defp rehydrate_tool_inventory(_, selected, fun) when is_function(fun, 1),
    do: index_tool_names(fun.(selected))

  defp index_tool_names(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn %{name: name} = tool, {:ok, index} ->
      if Map.has_key?(index, name) do
        {:halt, {:error, {:duplicate_tool_name, name}}}
      else
        {:cont, {:ok, Map.put(index, name, tool)}}
      end
    end)
  end

  defp limits(state) do
    usage = state.usage_limits || %UsageLimits{}
    data = Map.new(@limits, &{Atom.to_string(&1), Map.fetch!(state, &1)})
    usage = Map.from_struct(usage) |> Map.update!(:accounting, &Atom.to_string/1)

    data =
      if state.max_concurrent_tools,
        do: Map.put(data, "max_concurrent_tools", state.max_concurrent_tools),
        else: data

    JSON.normalize(
      data
      |> Map.put("usage", usage)
      |> Map.put("output_retries", state.agent.output_retries)
    )
  end

  defp restore_limits(current, stored) do
    old = ExAgent.Continuation.Authority.limits_load(stored)
    {:ok, UsageLimits.intersect(current, old)}
  end

  defp minimum(nil, b), do: b
  defp minimum(a, nil), do: a
  defp minimum(a, b), do: min(a, b)
end
