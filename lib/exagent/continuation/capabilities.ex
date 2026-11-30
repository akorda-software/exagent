defmodule ExAgent.Continuation.Capabilities do
  @moduledoc false

  alias ExAgent.Classifier.Guard, as: ClassifierGuard

  @frames [:agent, :agent_delegate, :composition, :flow]
  @agent_frames [:agent, :agent_delegate]
  @workflow_frames [:composition, :flow]
  @workflow_projection {:unsupported, :composition_request_projection}

  # Keep admission policy and its diagnostic together. Frame-specific journal
  # proofs, state checks and the order of admission checks belong to their callers.
  @rows [
    {:handoff, "Static model-directed handoff", [:agent], {:unsupported, :continuation_handoff}},
    {:deferral, "Deferred tool result", @agent_frames, :deferral},
    {:input_guard, "Pure input guardrail", [:agent], :guardrail},
    {:stream_guard, "Pure stream guardrail", [:agent], :guardrail},
    {:output_guard, "Pure final output guardrail", [:agent], :guardrail},
    {:tool_guard, "Pure tool-input and tool-output guardrails", [:agent | @workflow_frames],
     :guardrail},
    {:guarded_delegation, "Tool guardrails alongside durable delegation", @workflow_frames,
     {:guardrail, :agent_continuation_delegation}},
    {:guarded_rehydration, "Tool guardrails with custom tool rehydration", [],
     {:guardrail, :agent_continuation_rehydrate_tools}},
    {:classifier_guard, "Inline classifier guardrail", [], :guardrail},
    {:classifier_tool, "Classifier as a journaled tool", @frames, nil},
    {:code_mode, "Tool program (code mode)", [], {:unsupported, {:code_mode, :continuation}}},
    {:spend_budget, "Shared spend budget on an agent definition", @frames, nil},
    {:context_overflow, "Provider context-overflow recovery", [],
     {:by_frame,
      %{
        agent: {:unsupported, :context_overflow_recovery},
        agent_delegate: {:unsupported, :context_overflow_recovery},
        composition: @workflow_projection,
        flow: @workflow_projection
      }}},
    {:plan, "Plan with its journal-backed projection", @frames, nil},
    {:history_projection, "Other rewrites of model request history", @agent_frames,
     @workflow_projection},
    {:request_change, "Changes to bound tools or model settings between requests", @agent_frames,
     {:unsupported, :composition_request_change}},
    {:prompted_map, "Prompted JSON map output", @agent_frames, @workflow_projection},
    {:strict_output, "Provider-constrained structured output", @agent_frames,
     {:unsupported, :continuation_strict_output}},
    {:strict_tools, "Provider-constrained function tools", @agent_frames,
     {:unsupported, :continuation_strict_tools}},
    {:output_repair, "Lenient structured output repair", @agent_frames,
     {:unsupported, :continuation_output_repair}},
    {:compact_output_schema, "Compact prompted output schema format", @agent_frames,
     {:unsupported, :continuation_compact_output_schema}},
    {:prompted_union, "Prompted union output", @agent_frames,
     {:unsupported, :continuation_prompted_union}},
    {:output_checks, "Non-blocking output checks", @agent_frames,
     {:unsupported, :continuation_output_checks}},
    {:output_override, "Per-run output override", [],
     {:unsupported, :continuation_output_override}},
    {:max_depth, "Delegation depth limit", [], {:unsupported, :continuation_max_depth}},
    {:map_without_tool, "Native JSON map or map output with free text", @agent_frames,
     {:unsupported, :composition_json_output_without_tool}},
    {:steering, "Live steering", [], {:unsupported, :continuation_steering}},
    {:capability_skip, "Capability-supplied model answer before dispatch", [:live],
     {:unsupported, {:capability_skip, :continuation}}},
    {:capability_recover, "Capability-supplied answer after model failure", [:live],
     {:unsupported, {:capability_recover, :continuation}}},
    {:manual_reconcile, "Operator-supplied tool outcome via reconcile/5", @agent_frames,
     :unsupported_operation},
    {:lookup_reconcile, "Declared tool lookup via reconcile_tool/4", @frames, nil},
    {:read_retry, "Retry of a pending read tool", @frames, :unsupported_operation},
    {:write_retry, "Manual retry of a write with accepted duplicate risk", @agent_frames,
     :unsupported_operation},
    {:model_retry, "Retry of a lost model request", [:agent, :agent_delegate, :flow],
     :unsupported_operation}
  ]
  @features Map.new(@rows, fn {feature, _, frames, reason} -> {feature, {frames, reason}} end)

  def rows, do: @rows

  def check(feature, frame, detail \\ nil) do
    {frames, reason} = Map.fetch!(@features, feature)
    if frame in frames, do: :ok, else: {:error, reason(reason, frame, detail)}
  end

  def reject(feature) do
    {_, reason} = Map.fetch!(@features, feature)
    {:error, reason}
  end

  defp reason(:deferral, _, {code, name})
       when code in [:tool_requires_deferral, :deferral_unsupported],
       do: {code, name}

  defp reason(:guardrail, frame, stage),
    do: reason({:guardrail, guardrail_boundary(frame)}, frame, stage)

  defp reason({:guardrail, boundary}, _, stage), do: {:unsupported, {:guardrail, stage, boundary}}
  defp reason({:by_frame, reasons}, frame, _), do: Map.fetch!(reasons, frame)
  defp reason(reason, _, _), do: reason

  defp guardrail_boundary(:agent), do: :classifier_continuation
  defp guardrail_boundary(:agent_delegate), do: :agent_continuation_delegate
  defp guardrail_boundary(frame) when frame in @workflow_frames, do: :composition

  def workflow(10), do: :composition
  def workflow(11), do: :flow

  def frame(version, _parent) when version in [10, 11], do: workflow(version)
  def frame(_, nil), do: :agent
  def frame(_, _parent), do: :agent_delegate

  def record_frame(%{"record_version" => 1}), do: :agent

  def record_frame(%{
        "execution" => %{"progress" => %{"runtime" => %{"frame_version" => version}}}
      })
      when version in [10, 11], do: workflow(version)

  def record_frame(_), do: :unknown

  def run_frame(%{continuation: nil}), do: :live
  def run_frame(state), do: frame(state.continuation_version, state.parent_run_id)

  def structured_output(agent, frame) do
    with :ok <- strict_tools(agent, frame), do: output_policy(agent, frame)
  end

  defp strict_tools(%{strict_tools: true}, frame), do: check(:strict_tools, frame)
  defp strict_tools(_, _), do: :ok

  defp output_policy(%{output_strict: true}, frame), do: check(:strict_output, frame)

  defp output_policy(%{output_repair: :lenient}, frame), do: check(:output_repair, frame)

  defp output_policy(%{output_schema_format: :compact}, frame),
    do: check(:compact_output_schema, frame)

  defp output_policy(%{output_checks: [_ | _]}, frame), do: check(:output_checks, frame)

  defp output_policy(%{output_mode: :prompted, output: output} = agent, frame)
       when is_list(output),
       do: ExAgent.Run.Output.structural_mode(agent, frame)

  defp output_policy(_, _), do: :ok

  def structured_output_tree(agent, frame) do
    with :ok <- structured_output(agent, frame) do
      delegate_frame = if frame == :agent, do: :agent_delegate, else: frame

      delegates =
        for %{delegation: %{delegate: %ExAgent{} = child}} <- agent.tools,
            do: {child, delegate_frame}

      handoffs = for %{agent: child} <- agent.handoffs, do: {child, frame}

      Enum.reduce_while(delegates ++ handoffs, :ok, fn {child, child_frame}, :ok ->
        case structured_output_tree(child, child_frame) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  def guardrails(rules, frame) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case check(guardrail_feature(rule), frame, rule.stage) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp guardrail_feature(%ClassifierGuard{}), do: :classifier_guard
  defp guardrail_feature(%{stage: :input}), do: :input_guard
  defp guardrail_feature(%{stage: :stream}), do: :stream_guard
  defp guardrail_feature(%{stage: :output}), do: :output_guard

  defp guardrail_feature(%{stage: stage}) when stage in [:tool_input, :tool_output],
    do: :tool_guard
end
