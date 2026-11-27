defmodule ExAgent.Continuation.Frame.Node do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Message, Model, Retention, UsageLimits}

  alias ExAgent.Continuation.{
    Authority,
    Frame,
    GuardrailEvidence,
    HandoffCatalog,
    HandoffJournal,
    MemoryPolicy,
    PlanProjection,
    Record,
    Retry
  }

  alias ExAgent.Continuation.Frame.{Delegation, Inventory, Position, Tree, WorkflowEvidence}
  alias ExAgent.Server.Snapshot
  alias ExAgent.Tool.JSON

  @fields ~w(frame_version cursor run_id first_new_message_index run_step model_request_id tool_retries output_retries_used tool_return_bytes selected_tools model_data settings limits permissions scope outcomes output_fingerprint)
  @limits [:max_steps, :max_payload_bytes, :max_history_bytes, :tool_timeout]

  def capture(state, config, cursor, children \\ %{}, previous_tools \\ %{}) do
    with {:ok, scope} <- ExecutionScope.export_node(state.execution_scope),
         {:ok, binding} <- Model.continuation_binding(state.model),
         {:ok, model_data} <- dump_model(state.model, config),
         {:ok, selected} <- Inventory.inventory(Map.values(state.prepared_tools), previous_tools),
         # The run's settings, where its next request starts. A request's own
         # settings (a hook may change them) stay in its request data.
         {:ok, settings} <- JSON.normalize(Map.from_struct(state.base_settings || state.settings)),
         {:ok, limits} <- limits(state),
         {:ok, output_hash} <- Inventory.output_fingerprint(state.params) do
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
        with :ok <- Frame.validate(frame), do: {:ok, frame}
      else
        with {:ok, tree} <- ExecutionScope.export_tree(state.execution_scope) do
          frame =
            frame
            |> Map.put("scope", tree)
            |> Map.put("children", children)

          with :ok <- Frame.validate(frame), do: {:ok, frame}
        end
      end
    end
  rescue
    _ -> {:error, :unrepresentable_continuation_frame}
  end

  def validate(frame) do
    with true <-
           Record.exact?(
             frame,
             fields(frame)
           ) and frame["frame_version"] == 3,
         :ok <- Delegation.validate_scope(frame),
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
      restore_node(state, Tree.child_record(record, id), config)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_composition_node}
    end
  end

  defp restore_node(state, record, config) do
    frame = record["execution"]["progress"]["runtime"]

    with :ok <- Frame.validate(frame),
         permission_floor = Authority.policy_load(frame["permissions"]),
         {:ok, guardrail_policy} <- restore_guardrail_policy(state, record, config, frame),
         {:ok, memory_policy} <- MemoryPolicy.verify(state.agent, frame),
         :ok <- restore_graph(record, frame),
         :ok <- children_valid(record, frame),
         :ok <- Position.outcomes_valid(frame),
         true <- frame["run_id"] == record["execution"]["run_id"],
         {:ok, handoff_catalog} <- HandoffCatalog.verify(state.agent, config, frame["handoff"]),
         true <-
           Enum.all?(
             [:definition, :policy, :model_ref],
             &(config[&1] == record["execution"][Atom.to_string(&1)])
           ),
         {:ok, {snapshot, messages}} <-
           Record.snapshot_with_history(
             record["snapshot"],
             {config.store.namespace, :agent, config.id}
           ),
         :ok <- Position.executable(messages),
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
         {:ok, tools} <- Inventory.restore_tools(declared, frame["selected_tools"], config),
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
       when durable_version in [10, 11], do: WorkflowEvidence.certify(original)

  defp restore_graph(record, _),
    do: Tree.graph_evidence(Map.get(record, :trusted_tree_record, record))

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
         :ok <- WorkflowEvidence.certify(original),
         do: :ok
  end

  defp restore_position(record, frame, messages) do
    with :ok <- Position.position_consistent(record, frame, messages),
         do: Position.outcomes_consistent(record, frame, messages)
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

  defp validate_child_data(record, id) do
    child_record = Tree.child_record(record, id)
    frame = child_record["execution"]["progress"]["runtime"]
    [namespace, "agent", key] = record["key"]
    child = record["execution"]["progress"]["runtime"]["children"][id]

    with true <- is_nil(child["result_omitted"]),
         :ok <- Frame.validate_child_binding(record, id),
         {:ok, {_, messages}} <-
           Record.snapshot_with_history(child_record["snapshot"], {namespace, :agent, key}),
         :ok <- Position.executable(messages),
         :ok <- restore_position(child_record, frame, messages) do
      :ok
    else
      false -> {:error, :omitted_payload_history}
      {:error, _} = error -> error
    end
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

    with :ok <- Frame.validate(frame),
         :ok <- Tree.graph_evidence(record),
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
