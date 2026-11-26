defmodule ExAgent.Run.Restore do
  @moduledoc false
  # Single-agent continuation glue: restored delegated child trees, scope
  # rejoining, model/output preflight, writer opening and model reconciliation.

  alias ExAgent.{Model, ModelRequestParameters, Tool}
  alias ExAgent.Continuation.{Frame, Writer}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.{Handoff, Loop, Output}

  def validate_model_reconciliation(agent, record, config),
    do: validate_reconciled_model(agent, config, &Frame.restore(&1, record, config))

  def validate_workflow_model_reconciliation(agent, record, config, run),
    do:
      validate_reconciled_model(
        agent,
        config,
        &Frame.restore_composition_node(&1, record, config, run)
      )

  defp validate_reconciled_model(%ExAgent{} = agent, config, restore) when is_map(config) do
    with {:ok, state, frame, _} <- restore.(Run.init_state(agent, nil, [])),
         {:ok, data} <- Frame.dump_model(state.model, config),
         true <- data === frame["model_data"],
         state = %{state | continuation_frame: frame},
         # Administrative validation, not a run: the callback's reason is returned as is.
         {:ok, _} <- continuation_model_preflight_with_outputs(state, &Model.validate_resume/4),
         {mode, outputs, allow_text, object} = Output.output_config(state.agent),
         params = %ModelRequestParameters{
           function_tools: Map.values(state.prepared_tools),
           output_tools: outputs,
           output_functions: Output.output_functions(state.agent),
           json_output_tools: Output.json_output_tools(state.agent),
           output_mode: mode,
           output_object: object,
           allow_text_output: allow_text,
           instructions: state.agent.instructions
         },
         {:ok, state} <- Output.prepare_request_output(%{state | params: params}),
         :ok <- Loop.check_model_requirements(state),
         :ok <- Retention.check(List.last(state.messages), state.max_payload_bytes, :response),
         :ok <- Run.retention_input(state) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_model_reconciliation}
  end

  defp validate_reconciled_model(_, _, _), do: {:error, :invalid_model_reconciliation}

  def restore_scope(%{continuation_frame: nil} = state), do: {:ok, state}

  def restore_scope(state) do
    with {:ok, nodes} <- join_restored_nodes(state, state.continuation_nodes, %{}),
         :ok <-
           ExAgent.Continuation.Frame.restore_scope(
             state.execution_scope,
             state.continuation_frame
           ),
         :ok <- restore_handoff_limits(state),
         :ok <- check_restored_batch(state),
         :ok <-
           Enum.reduce_while(nodes, :ok, fn {_, node}, :ok ->
             case check_restored_batch(node.state) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end) do
      {:ok, %{state | continuation_nodes: nodes}}
    end
  end

  defp restore_handoff_limits(state) do
    Enum.reduce_while(state.handoff_usage_limits, :ok, fn limits, :ok ->
      case ExecutionScope.restrict_usage(state.execution_scope, limits) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_restored_batch(%{continuation_frame: %{"cursor" => "batch"}} = state),
    do: ExecutionScope.check_reserved_tools(state.execution_scope, state.model_request_id)

  defp check_restored_batch(_), do: :ok

  defp join_restored_nodes(_, pending, joined) when map_size(pending) == 0, do: {:ok, joined}

  defp join_restored_nodes(root, pending, joined) do
    case Enum.find(pending, fn {_, node} ->
           node.state.parent_run_id == root.run_id or
             Map.has_key?(joined, node.state.parent_run_id)
         end) do
      nil ->
        {:error, :invalid_continuation_tree}

      {id, node} ->
        parent =
          if node.state.parent_run_id == root.run_id,
            do: root,
            else: joined[node.state.parent_run_id].state

        with {:ok, scope} <-
               ExecutionScope.join(
                 parent.execution_scope,
                 id,
                 node.state.model,
                 Keyword.put(node.options, :rate_limiter, node.state.agent.rate_limiter)
               ) do
          node = %{node | state: %{node.state | execution_scope: scope}}
          join_restored_nodes(root, Map.delete(pending, id), Map.put(joined, id, node))
        end
    end
  end

  def restore_children(state, record, config) do
    children = Map.get(record["execution"]["progress"]["runtime"], "children", %{})

    with {:ok, nodes} <- restore_child_nodes(state, record, config, children, %{}),
         do: {:ok, %{state | continuation_nodes: nodes}}
  end

  defp restore_child_nodes(_, _, _, pending, nodes) when map_size(pending) == 0, do: {:ok, nodes}

  defp restore_child_nodes(root, record, config, pending, nodes) do
    case Enum.find(pending, fn {_, child} ->
           child["parent_run_id"] == root.run_id or Map.has_key?(nodes, child["parent_run_id"])
         end) do
      nil ->
        {:error, :invalid_continuation_tree}

      {id, child} ->
        parent =
          if child["parent_run_id"] == root.run_id,
            do: root,
            else: nodes[child["parent_run_id"]].state

        parent_config =
          if parent.run_id == root.run_id, do: config, else: nodes[parent.run_id].config

        with {:ok, %Tool{delegation: %ExAgent.Continuation.Delegation{} = descriptor}} <-
               ExAgent.Continuation.Frame.delegation_tool(
                 parent.agent.tools,
                 child["call"],
                 parent_config
               ),
             {:ok, agent, prompt, options, child_config} <-
               ExAgent.Continuation.Delegation.resolve(
                 descriptor,
                 Run.build_context(parent),
                 child["call"]["args"]
               ),
             child_config =
               Map.merge(
                 config,
                 Map.take(child_config, [
                   :definition,
                   :policy,
                   :model_ref,
                   :model_codec,
                   :rehydrate_tools
                 ])
               ),
             options = child_options(parent, options),
             initial = Run.init_state(agent, prompt, options),
             {:ok, restored, frame, floor} <-
               ExAgent.Continuation.Frame.restore(
                 initial,
                 ExAgent.Continuation.Frame.child_record(record, id),
                 child_config
               ),
             restored = %{
               restored
               | parent_run_id: parent.run_id,
                 root_run_id: root.run_id,
                 continuation_frame: frame
             },
             :ok <- continuation_model_preflight(restored),
             :ok <- Run.retention_input(restored) do
          deadline =
            if child["deadline_at"],
              do:
                System.monotonic_time(:millisecond) + child["deadline_at"] -
                  System.system_time(:millisecond)

          deadline =
            Enum.reject([deadline, options[:deadline]], &is_nil/1) |> Enum.min(fn -> nil end)

          options =
            options
            |> Keyword.put(:permission_floor, floor)
            |> Keyword.put(:usage_limits, restored.usage_limits)
            |> Keyword.put(:deadline, deadline)

          node = %{state: restored, config: child_config, options: options}

          restore_child_nodes(
            root,
            record,
            config,
            Map.delete(pending, id),
            Map.put(nodes, id, node)
          )
        else
          {:error, _} = error -> error
          _ -> {:error, :continuation_delegation_changed}
        end
    end
  end

  def child_options(parent, options) do
    options
    |> Keyword.drop([:run_id, :execution_scope, :continuation, :message_history])
    |> Keyword.put_new(:deps, parent.deps)
    |> Keyword.put(:parent_context, parent)
    |> Keyword.put(:trace_context, parent.trace_context)
    |> Keyword.put(:observability, parent.observability)
  end

  def open_continuation(state, opts) do
    case opts[:continuation] do
      nil ->
        {:ok, state}

      config ->
        with :ok <- check_new_input(state),
             {:ok, state} <- Handoff.prepare_history(state),
             {:ok, outputs} <- continuation_model_preflight_with_outputs(state),
             :ok <- check_restored_final_step(state),
             {:ok, prepared} <- Loop.prepare_agent_tools(state.agent.tools, outputs),
             tools = Enum.map(state.agent.tools, &Map.fetch!(prepared, &1.name)),
             {:ok, pid, data} <-
               Writer.open(
                 state,
                 config,
                 opts[:continuation_record],
                 opts[:continuation_reference]
               ) do
          {scope, error} =
            case data do
              {:error, reason} ->
                {state.execution_scope, reason}

              _ ->
                case Writer.attempt_deadline(pid) do
                  {:ok, deadline} ->
                    {ExecutionScope.limit_deadline(state.execution_scope, deadline), nil}

                  {:error, reason} ->
                    {state.execution_scope, reason}
                end
            end

          attempt = if is_map(data), do: data["execution"]["attempt_id"]

          {:ok,
           %{
             state
             | agent: %{state.agent | tools: tools},
               execution_scope: scope,
               continuation: pid,
               job_result: config[:job_result] == true,
               continuation_error: error,
               attempt_id: attempt
           }}
        end
    end
  end

  defp check_restored_final_step(state) do
    if match?(%{"cursor" => "batch"}, state.continuation_frame) and Loop.final_step?(state),
      do: {:error, {:max_steps_exceeded, state.max_steps}},
      else: :ok
  end

  # An agent record exists only after its initial input passed. A resume
  # continues that logical run and carries no new user input.
  defp check_new_input(%{continuation_frame: nil} = state),
    do: ExAgent.Run.Capabilities.check_guardrails(state, :input, state.prompt)

  defp check_new_input(_state), do: :ok

  def continuation_model_preflight(state) do
    with {:ok, _} <- continuation_model_preflight_with_outputs(state), do: :ok
  end

  defp continuation_model_preflight_with_outputs(state, preflight \\ &model_preflight/4) do
    if state.handoff_journal do
      preflight_outputs(state, preflight)
    else
      with :ok <- Handoff.check_durable(state.agent), do: preflight_outputs(state, preflight)
    end
  end

  defp preflight_outputs(state, preflight) do
    {mode, outputs, allow_text, object} = Output.output_config(state.agent)

    tools =
      if state.continuation_frame && state.run_step > 0 &&
           not (state.handoff_journal != nil and is_nil(state.model_request_id)),
         do: Map.values(state.prepared_tools),
         else: state.agent.tools ++ ExAgent.Handoff.tools(state.agent.handoffs)

    params = %ModelRequestParameters{
      function_tools: tools,
      output_tools: outputs,
      output_functions: Output.output_functions(state.agent),
      json_output_tools: Output.json_output_tools(state.agent),
      output_mode: mode,
      output_object: object,
      allow_text_output: allow_text,
      instructions: state.agent.instructions
    }

    restored =
      if state.continuation_retry,
        do:
          ExAgent.Continuation.RequestData.restore(
            %{state | params: params},
            state.continuation_retry["data"]
          ),
        else: {:ok, %{state | params: params}}

    with :ok <- ExAgent.Continuation.Frame.validate_output(state.continuation_frame, params),
         {:ok, state} <- restored,
         :ok <- if(state.continuation_retry, do: Handoff.check_audio_input(state), else: :ok) do
      params =
        if state.continuation_retry,
          do: %{
            state.params
            | idempotency_key: state.continuation_retry["plan"]["idempotency_key"]
          },
          else: state.params

      case preflight.(
             state.model,
             state.request_messages || state.messages,
             state.settings,
             Output.model_params(params)
           ) do
        :ok -> {:ok, outputs}
        {:error, _} = error -> error
      end
    end
  rescue
    _ -> {:error, :invalid_continuation_configuration}
  end

  # The continuation preflight of a run's model, before resuming and before each
  # request. A failure reported by the model layer has the single model failure
  # shape of a run, as if the request had been dispatched; only a missing or
  # broken callback keeps its own reason. An invalid Fallback group reports the
  # RequestError of its request.
  @doc false
  def model_preflight(model, messages, settings, params) do
    with :ok <- Model.validate_for_run(model),
         :ok <- Model.validate_resume(model, messages, settings, Output.model_params(params)) do
      :ok
    else
      {:error, reason}
      when reason in [
             :model_continuation_preflight_required,
             :invalid_model_continuation_preflight
           ] ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:model_request_failed, %{ExAgent.RequestError.wrap(reason) | model: nil}}}
    end
  end
end
