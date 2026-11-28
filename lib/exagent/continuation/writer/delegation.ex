defmodule ExAgent.Continuation.Writer.Delegation do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Message, Retention}
  alias ExAgent.Continuation.{Authority, Deferral, Frame, Outcome, Record, Retry}

  alias ExAgent.Continuation.Writer.{Checkpoints, Effects}
  alias ExAgent.Message.Part.ToolReturn

  def child(s, parent, call) do
    runtime = s.record["execution"]["progress"]["runtime"]

    case Frame.child_for(runtime, parent.run_id, parent.model_request_id, call.tool_call_id) do
      nil ->
        {:reply, nil, s}

      {_, %{"status" => "completed", "result_omitted" => omitted}} when not is_nil(omitted) ->
        {:reply, {:error, :omitted_payload_history}, s}

      {_, %{"status" => "completed", "result" => value}} ->
        {:reply, {:completed, value}, s}

      {id, _} ->
        progress =
          put_in(
            s.record["execution"]["progress"],
            ["runtime", "children", id, "status"],
            "running"
          )

        {reply, s} =
          Checkpoints.write(
            s,
            "node_checkpoint",
            Checkpoints.worker(s, %{
              "node_id" => id,
              "snapshot" => s.record["snapshot"],
              "progress" => progress
            })
          )

        {:reply, if(match?({:ok, _}, reply), do: {:resume, s.nodes[id]}, else: reply), s}
    end
  end

  def attach(s, parent, run, call, config, options, owner) do
    with {:ok, scope} <-
           join_run(parent.execution_scope, run, options, owner),
         run = %{
           run
           | execution_scope: scope,
             parent_run_id: parent.run_id,
             root_run_id: parent.root_run_id,
             continuation: self(),
             attempt_id: s.record["execution"]["attempt_id"]
         },
         {:ok, frame} <- capture_new_delegate(run, config, parent.execution_scope),
         {:ok, tree} <- ExecutionScope.export_tree(s.scope),
         schema_hash =
           Frame.node(s.record["execution"]["progress"]["runtime"], parent.run_id)[
             "selected_tools"
           ][call.tool_name],
         {:ok, call_hash} <- Outcome.call_hash(Effects.original_call(parent, call.tool_call_id)),
         {:ok, args} <- ExAgent.Tool.JSON.normalize(call.args) do
      child = %{
        "parent_run_id" => parent.run_id,
        "parent_request_id" => parent.model_request_id,
        "parent_response" => Message.to_json([List.last(parent.messages)]),
        "parent_result" => nil,
        "call" => %{
          "call_id" => call.tool_call_id,
          "tool_name" => call.tool_name,
          "args" => args,
          "schema_hash" => schema_hash,
          "call_hash" => call_hash
        },
        "definition" => config.definition,
        "policy" => config.policy,
        "model_ref" => config.model_ref,
        "deadline_at" =>
          if(options[:deadline],
            do:
              max(
                System.system_time(:millisecond) + options[:deadline] -
                  System.monotonic_time(:millisecond),
                0
              )
          ),
        "frame" => frame,
        "snapshot" => Checkpoints.capture_snapshot(run, s),
        "result" => nil,
        "result_omitted" => nil,
        "outcome" => nil,
        "status" => "running"
      }

      runtime = s.record["execution"]["progress"]["runtime"]
      runtime = runtime |> put_in(["children", run.run_id], child) |> Frame.with_scope(tree)
      progress = Map.put(s.record["execution"]["progress"], "runtime", runtime)

      s = %{
        s
        | nodes: Map.put(s.nodes, run.run_id, %{state: run, config: config, options: options})
      }

      payload =
        Checkpoints.worker(s, %{"snapshot" => s.record["snapshot"], "progress" => progress})

      case Frame.validate(runtime) do
        :ok ->
          {reply, s} = Checkpoints.write_node(s, run, "checkpoint", payload)
          {:reply, if(match?({:ok, _}, reply), do: {:ok, run}, else: reply), s}

        error ->
          {:reply, error, s}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def finish_child(s, run, progress, output) do
    # Persist the actual post-hook value. A minimal omission is reserved before
    # Model IO so an oversized value cannot turn into permission to replay hooks.
    portable =
      with {:ok, _} <- ExAgent.Tool.JSON.encoded_result(output),
           do: {:ok, output |> Jason.encode!() |> Jason.decode!()}

    operation = "node_checkpoint"
    base = put_in(progress, ["runtime", "children", run.run_id, "status"], "completed")

    candidate =
      case portable do
        {:ok, value} -> put_in(base, ["runtime", "children", run.run_id, "result"], value)
        _ -> base
      end

    payload =
      Checkpoints.worker(s, %{
        "node_id" => run.run_id,
        "snapshot" => s.record["snapshot"],
        "progress" => candidate
      })

    capacity =
      if match?({:ok, _}, portable),
        do: Checkpoints.command_capacity(s, operation, payload),
        else: {:error, :unrepresentable_child_result}

    case capacity do
      :ok ->
        {reply, next} = Checkpoints.write(s, operation, payload)
        {:reply, Checkpoints.ok(reply), next}

      {:error, reason} ->
        marker =
          Retention.marker(:checkpoint, Retention.bytes(output), Checkpoints.checkpoint_limit(s))

        omitted = put_in(base, ["runtime", "children", run.run_id, "result_omitted"], marker)
        {reply, next} = Checkpoints.write(s, operation, %{payload | "progress" => omitted})
        {:reply, if(match?({:ok, _}, reply), do: {:error, reason}, else: reply), next}
    end
  end

  def node_config(s, id), do: if(id == s.scope.run_id, do: s.config, else: s.nodes[id].config)

  def tool_resolution(s, run, parts, controls, settle_error, failure)
      when not is_nil(failure) and
             (not is_nil(run.parent_run_id) or failure == :execution_uncertain) do
    selected =
      Enum.find(Enum.zip(parts, controls), fn {_, control} -> control === {false, failure} end)

    execution = s.record["execution"]
    runtime = execution["progress"]["runtime"]

    # Propagate only the selected failure, after all results in this batch have
    # arrived. The writer keeps the proof for this attempt and model request.
    with {part, _} <- selected,
         reason when not is_nil(reason) <-
           refusal_reason(s, runtime, run, part, settle_error, failure),
         false <- Enum.any?(parts, &(&1.status == :unknown)),
         false <- unresolved_in_run?(execution, run) do
      s =
        if Map.has_key?(s.nodes, run.run_id) do
          put_in(s.nodes[run.run_id][:pre_dispatch_failure], {run.model_request_id, reason})
        else
          s
        end

      reply = if failure == :execution_uncertain, do: {:child_refusal, reason}, else: :ok
      {:reply, reply, s}
    else
      _ -> {:reply, :ok, s}
    end
  end

  def tool_resolution(s, _, _, _, _, _), do: {:reply, :ok, s}

  defp refusal_reason(s, runtime, run, %ToolReturn{status: :not_executed} = part, nil, failure)
       when not is_nil(run.parent_run_id) and failure != :execution_uncertain do
    request_id = run.model_request_id

    with %{"cursor" => "batch", "model_request_id" => ^request_id} = frame <-
           Frame.node(runtime, run.run_id),
         %{
           "state" => "confirmed",
           "intent" => %{"payload" => %{"phase" => "pre_dispatch"}},
           "outcome" => %{
             "status" => "not_executed",
             "data" => %{"phase" => "final", "result_hash" => hash}
           }
         } <- Effects.frame3_effect(s.record, frame, part.tool_call_id),
         {:ok, ^hash} <- Outcome.hash(part) do
      Retention.reason(failure)
    else
      _ -> nil
    end
  end

  defp refusal_reason(
         s,
         runtime,
         run,
         %ToolReturn{status: :failed, tool_call_id: call_id},
         :execution_uncertain,
         :execution_uncertain
       ) do
    with {id, %{"frame" => %{"model_request_id" => request_id}}} <-
           Frame.child_for(runtime, run.run_id, run.model_request_id, call_id),
         {^request_id, reason} <- s.nodes[id][:pre_dispatch_failure] do
      reason
    else
      _ -> nil
    end
  end

  defp refusal_reason(_, _, _, _, _, _), do: nil

  defp unresolved_in_run?(execution, %{parent_run_id: nil}),
    do: Record.unresolved?(execution) or Deferral.count(execution) > 0

  defp unresolved_in_run?(execution, run) do
    children = Record.tree_children(execution)

    in_run? = fn effect ->
      in_subtree?(children, effect["intent"]["payload"]["run_id"], run.run_id)
    end

    Enum.any?(execution["effects"], fn {id, effect} ->
      Retry.active_uncertain?(execution, id, effect) and in_run?.(effect)
    end) or
      Enum.any?(Deferral.open(execution), fn {_, effect} -> in_run?.(effect) end)
  end

  defp in_subtree?(_, run_id, run_id), do: true
  defp in_subtree?(_, nil, _), do: false

  defp in_subtree?(children, run_id, ancestor),
    do: in_subtree?(children, children[run_id]["parent_run_id"], ancestor)

  def delegation_outcome(s, run, part, id, phase) do
    runtime = s.record["execution"]["progress"]["runtime"]
    child = runtime["children"][id]
    previous = child["outcome"]

    cond do
      child["status"] != "completed" or
          not Outcome.final_status?("succeeded", Atom.to_string(part.status), part) ->
        {:reply, {:error, :execution_uncertain}, s}

      previous && previous["data"]["phase"] == "final" ->
        reply =
          if Outcome.hash(part) == {:ok, previous["data"]["result_hash"]},
            do: :ok,
            else: {:error, :continuation_outcome_mismatch}

        {:reply, reply, s}

      phase == "raw" and not is_nil(previous) ->
        {:reply, {:error, :continuation_outcome_mismatch}, s}

      phase == "final" and is_nil(previous) ->
        {:reply, {:error, :continuation_outcome_unavailable}, s}

      true ->
        raw_hash = if previous, do: previous["data"]["raw_hash"], else: nil
        {:ok, outcome} = Outcome.new(part, phase, raw_hash)

        runtime =
          runtime
          |> Frame.put_outcome(run.run_id, part)
          |> put_in(["children", id, "outcome"], outcome)
          |> put_in(["children", id, "parent_result"], Outcome.encode(part))

        progress = Map.put(s.record["execution"]["progress"], "runtime", runtime)

        {reply, s} =
          Checkpoints.write(
            s,
            "delegation_outcome",
            Checkpoints.worker(s, %{
              "node_id" => id,
              "snapshot" => s.record["snapshot"],
              "progress" => progress
            })
          )

        {:reply, Checkpoints.ok(reply), s}
    end
  end

  def capture_new_delegate(run, config, parent_scope) do
    case Frame.capture(run, config, "request") do
      {:error, _} = error ->
        with :ok <- ExecutionScope.discard_empty_child(parent_scope, run.execution_scope),
             do: error

      {:ok, _} = captured ->
        captured
    end
  end

  def join_run(parent, run, options, owner) do
    options =
      options
      |> Keyword.put(:rate_limiter, run.agent.rate_limiter)
      |> Keyword.put(:spend_budget, run.agent.spend_budget)

    ExecutionScope.join_for(parent, run.run_id, run.model, options, owner)
  end

  def restrict_node10(s, parent_id, run, options) do
    root = s.record["execution"]["progress"]["runtime"]

    if root["frame_version"] in [10, 11] do
      parent = root["authority"][parent_id]

      usage =
        if parent_id == root["run_id"],
          do: parent["usage"],
          else: root["children"][parent_id]["frame"]["limits"]["usage"]

      with :ok <- ExAgent.UsageLimits.validate(run.usage_limits) do
        options =
          Authority.intersect(
            parent,
            usage,
            Keyword.put(options, :usage_limits, run.usage_limits)
          )

        {:ok, %{run | usage_limits: options[:usage_limits]}, options}
      end
    else
      {:ok, run, options}
    end
  end
end
