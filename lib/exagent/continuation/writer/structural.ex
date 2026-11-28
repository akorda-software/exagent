defmodule ExAgent.Continuation.Writer.Structural do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Message}
  alias ExAgent.Continuation.{Approval, Frame, OutputResolution, RequestData, Retry, ToolEvidence}

  alias ExAgent.Continuation.Writer.{Checkpoints, Delegation, Effects, Owner}
  alias ExAgent.Run.ToolBudget

  def restore_nodes(s, root, nodes) do
    active =
      root10(s)["children"]
      |> Enum.filter(fn {_, n} -> n["status"] in ~w(suspended running) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    with true <- s.scope == root and s.nodes == %{} and s.workers == %{},
         true <-
           root10(s)["frame_version"] in [10, 11] and
             s.record["execution"]["state"] == "claimed",
         true <- Enum.sort(Map.keys(nodes)) == active,
         true <-
           Enum.all?(nodes, fn {id, n} ->
             n.state.run_id == id and n.state.continuation == self() and
               n.state.continuation_version == root10(s)["frame_version"] and
               n.state.execution_scope.pid == root.pid
           end) do
      {reply, next} =
        if root10(s)["frontier"]["state"] == "quiescent",
          do: write10(%{s | nodes: nodes}, "frontier_open", %{}),
          else: {:ok, %{s | nodes: nodes}}

      {:reply, reply, next}
    else
      _ -> {:reply, {:error, :invalid_composition_restore}, s}
    end
  end

  def root10(s), do: s.record["execution"]["progress"]["runtime"]

  defp target10(run, id \\ nil),
    do:
      Map.merge(
        %{"run_id" => run.run_id, "request_id" => run.model_request_id},
        if(id, do: %{"call_id" => id}, else: %{})
      )

  def worker10(s, data),
    do: Checkpoints.worker(s, Map.put(data, "epoch", root10(s)["frontier"]["epoch"]))

  def write_pause10(s) do
    data = Checkpoints.with_pause_trace(%{"elapsed_ms" => Checkpoints.elapsed(s)}, s.pause_trace)
    write10(s, "pause", data)
  end

  def write10(s, operation, data) do
    payload = worker10(s, data)

    with :ok <- Checkpoints.command_capacity(s, operation, payload) do
      {reply, next} = Checkpoints.write(s, operation, payload)

      reply =
        case reply do
          {:ok, %{replayed: false}} -> :ok
          {:ok, _} -> {:error, :stale_receipt}
          error -> error
        end

      {reply, next}
    else
      error -> {error, s}
    end
  end

  def handle10({:model_begin, run}, _, s) do
    with :ok <- OutputResolution.preflight(run),
         :ok <- request_binding10(run, s),
         :ok <- Effects.admit_request(run),
         root = root10(s),
         {:ok, data} <-
           RequestData.capture(
             run,
             Frame.node(root, run.run_id),
             Delegation.node_config(s, run.run_id),
             root
           ),
         {:ok, data} <-
           ExAgent.Continuation.PlanProjection.capture(data, run, s.record["execution"]) do
      {reply, next} = write10(s, "begin_effect", Map.put(target10(run), "request_data", data))
      {:reply, reply, next}
    else
      error -> {:reply, error, s}
    end
  end

  def handle10({:model_done, run, response_json}, _, s) do
    with {:ok, frame} <- Frame.capture(run, Delegation.node_config(s, run.run_id), "response") do
      {reply, next} =
        write10(
          s,
          "outcome",
          Map.merge(target10(run), %{
            "response" => response_json,
            "model_data" => frame["model_data"]
          })
        )

      {:reply, reply, next}
    else
      error -> {:reply, error, s}
    end
  end

  def handle10({:batch, run}, _, s) do
    with :ok <-
           ExecutionScope.admit_tools(
             run.execution_scope,
             run.model_request_id,
             length(Message.Response.tool_calls(List.last(run.messages)))
           ) do
      {reply, next} = write10(s, "batch_begin", target10(run))
      {:reply, reply, next}
    else
      error -> {:reply, error, s}
    end
  end

  def handle10({:limits10, run}, _, s) do
    batch =
      root10(s)["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    {:reply, batch["limits"], s}
  end

  def handle10({:call10, run, id}, _, s) do
    batch =
      root10(s)["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    reviewed = Frame.reviewed_args10(s.record, run.run_id, run.model_request_id, id)
    {:reply, {:ok, Map.put(batch["calls"][id], :reviewed_args, reviewed)}, s}
  end

  def handle10({:admit, run, call, tool, nil, nil, reserved?}, _, s) do
    root = root10(s)

    batch =
      root["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    current = batch["calls"][call.tool_call_id]
    binding = current["binding"]
    original = binding["args"]
    {action, _} = ExecutionScope.decision(run.execution_scope, tool, original)

    cond do
      ExecutionScope.check_reserved_tools(run.execution_scope, run.model_request_id) != :ok ->
        {:reply, {:error, :usage_limit}, s}

      action == :deny ->
        {:reply, :deny, s}

      call.args !== original and
          not ExecutionScope.permits_edit?(run.execution_scope, tool.name, original, call.args) ->
        {:reply, :deny, s}

      action == :ask and current["state"] == "approval" and
          reviewer_denied10?(s.record, run, call.tool_call_id, binding) ->
        {:reply, :reviewer_denied, s}

      action == :ask and
          not match?(
            {:ask, _},
            Frame.permission10(s.record, run.run_id, run.model_request_id, binding)
          ) ->
        {:reply, {:error, :approval_mismatch}, s}

      action == :ask and
          not Frame.authorized10?(
            s.record,
            run.run_id,
            run.model_request_id,
            call.tool_call_id,
            binding
          ) ->
        {reply, next} =
          if root["frame_version"] == 11 and current["state"] == "approval" and
               root["frontier"]["state"] == "draining" and
               root["frontier"]["reason"] == "approval",
             do: {:ok, s},
             else: write10(s, "call_wait", target10(run, call.tool_call_id))

        {:reply, if(reply == :ok, do: :pending, else: reply), next}

      call.args !==
          Frame.dispatch_binding10(
            s.record,
            run.run_id,
            run.model_request_id,
            call.tool_call_id,
            binding
          )["args"] ->
        {:reply, {:error, :approval_mismatch}, s}

      true ->
        {reply, next} =
          if current["state"] == "approval",
            do:
              write10(
                s,
                "call_prepared",
                Map.put(target10(run, call.tool_call_id), "args", current["binding"]["args"])
              ),
            else: {:ok, s}

        {reply, next} =
          cond do
            reply != :ok ->
              {reply, next}

            error = Effects.stub_admission_error(run, tool) ->
              {error, next}

            not reserved? and ToolBudget.required?(tool, run) ->
              {:reserve_tool_budget, next}

            is_nil(tool.delegation) ->
              admit_effect10(next, run, call, tool)

            true ->
              {:ok, next}
          end

        {:reply, if(reply == :ok, do: :allow, else: reply), next}
    end
  end

  def handle10({:phase10, run, id, operation, data}, _, s) do
    {reply, next} = write10(s, operation, Map.merge(target10(run, id), data))
    {:reply, reply, next}
  end

  def handle10({:consume10, run, operation}, _, s) do
    {reply, next} = write10(s, operation, target10(run))
    {:reply, reply, next}
  end

  def handle10({:settle, _, parts, _}, _, s), do: {:reply, {:ok, parts}, s}

  def handle10({:tool_resolution, run, parts, _, error, _}, _, s) do
    cond do
      error ->
        {:reply, {:error, error}, s}

      root10(s)["frontier"]["reason"] == "fatal" ->
        # The certified controls already selected a deterministic fatal frontier.
        # This batch cannot acquire a successful resolution or consume history.
        {:reply, :ok, s}

      Enum.any?(parts, &(&1.status == :pending)) ->
        {:reply, :ok, s}

      true ->
        {reply, next} = write10(s, "tool_resolution", target10(run))
        {:reply, reply, next}
    end
  end

  def handle10({:output_resolution, run, decision, parts, output}, _, s) do
    with {:ok, entry} <-
           OutputResolution.new(run, decision, parts, output, Checkpoints.checkpoint_limit(s)) do
      {reply, next} = write10(s, "output_resolution", Map.put(target10(run), "resolution", entry))
      {:reply, reply, next}
    else
      error -> {:reply, error, s}
    end
  end

  def handle10({:reject_output, run, call, parts, reason}, {owner, _}, s) do
    root = root10(s)
    attempt = run.attempt_id
    node = root["children"][run.run_id]

    with %{"frame_version" => 11} <- root,
         %{"kind" => "step", "step_id" => step} <- node["link"],
         %{state: %{attempt_id: ^attempt, agent: agent}} <- s.nodes[run.run_id],
         true <- step_owner10?(s, attempt, step, owner),
         true <- ExAgent.Run.Output.pure_validators?(agent),
         {:ok, entry} <-
           OutputResolution.veto(
             run,
             call,
             parts,
             reason,
             node["output_ref"],
             Checkpoints.checkpoint_limit(s)
           ) do
      {reply, next} = write10(s, "output_resolution", Map.put(target10(run), "resolution", entry))
      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_continuation_worker}, s}
    end
  end

  def handle10({:finish, run, _output}, _, s) do
    step? = root10(s)["children"][run.run_id]["link"]["kind"] == "step"

    data =
      Map.merge(
        %{"node_id" => run.run_id},
        if(step?, do: %{"elapsed_ms" => Checkpoints.elapsed(s)}, else: %{})
      )

    {reply, next} = write10(s, if(step?, do: "step_output", else: "node_complete"), data)
    {:reply, reply, next}
  end

  def handle10({:reject_request, attempt, run_id, reason}, {owner, _}, s) do
    case root10(s)["children"][run_id]["link"] do
      %{"kind" => "delegate"} ->
        # A delegated refusal has never certified a failed workflow step.
        {:reply, :ok, s}

      %{"kind" => "step", "step_id" => step} ->
        if match?(%{state: %{attempt_id: ^attempt}}, s.nodes[run_id]) and
             step_owner10?(s, attempt, step, owner) do
          {reply, next} = reject_request10(s, run_id, reason)
          {:reply, reply, next}
        else
          {:reply, {:error, :invalid_continuation_worker}, s}
        end

      _ ->
        {:reply, {:error, :invalid_continuation_worker}, s}
    end
  end

  def handle10(:failed, from, s), do: failed10(from, s)

  def handle10({:pause, run, _parts}, _, s) do
    {reply, next} =
      if Owner.drained10(s, run.run_id) == :ok,
        do: write10(s, "node_suspend", %{"node_id" => run.run_id}),
        else: {{:error, :continuation_workers_not_quiescent}, s}

    {reply, next} =
      if reply == :ok and root10(s)["children"][run.run_id]["link"]["kind"] == "step" and
           next.workers == %{} and root10(s)["frame_version"] == 10,
         do: write_pause10(next),
         else: {reply, next}

    {:reply, if(reply == :ok, do: {:ok, Checkpoints.ref(next.record, next.config)}, else: reply),
     next}
  end

  def handle10({:child, parent, call}, _, s) do
    case Frame.child_for(root10(s), parent.run_id, parent.model_request_id, call.tool_call_id) do
      nil -> {:reply, nil, s}
      {_, %{"status" => "completed", "result" => value}} -> {:reply, {:completed, value}, s}
      {id, _} -> {:reply, {:resume, s.nodes[id]}, s}
    end
  end

  def handle10({:attach, parent, run, call, config, options}, {owner, _}, s) do
    with {:ok, run, options} <- Delegation.restrict_node10(s, parent.run_id, run, options),
         {:ok, scope} <-
           Delegation.join_run(parent.execution_scope, run, options, owner),
         run = %{
           run
           | execution_scope: scope,
             parent_run_id: parent.run_id,
             root_run_id: parent.root_run_id,
             continuation: self(),
             continuation_version: root10(s)["frame_version"],
             attempt_id: s.record["execution"]["attempt_id"]
         },
         {:ok, frame} <- Delegation.capture_new_delegate(run, config, parent.execution_scope),
         {:ok, authority} <- ExecutionScope.authority(scope) do
      batch =
        root10(s)["tool_batches"][
          ExAgent.Continuation.ToolEvidence.key(parent.run_id, parent.model_request_id)
        ]

      binding = batch["calls"][call.tool_call_id]["binding"]

      node = %{
        "parent_run_id" => parent.run_id,
        "link" =>
          Map.merge(binding, %{
            "kind" => "delegate",
            "parent_request_id" => parent.model_request_id,
            "call_id" => call.tool_call_id
          }),
        "definition" => config.definition,
        "policy" => config.policy,
        "model_ref" => config.model_ref,
        "output_ref" => nil,
        "frame" => frame,
        "snapshot" => Checkpoints.capture_snapshot(run, s),
        "status" => "running",
        "result" => nil,
        "result_omitted" => nil,
        "error" => nil
      }

      {reply, next} =
        write10(
          s,
          "node_attach",
          Map.merge(
            target10(parent, call.tool_call_id),
            %{
              "node_id" => run.run_id,
              "node" => node,
              "authority" => Map.delete(authority, "usage")
            }
          )
        )

      next =
        if reply == :ok,
          do: %{
            next
            | nodes:
                Map.put(next.nodes, run.run_id, %{state: run, config: config, options: options})
          },
          else: next

      {:reply, if(reply == :ok, do: {:ok, run}, else: reply), next}
    else
      error -> {:reply, error, s}
    end
  end

  def handle10(_, _, s), do: {:reply, {:error, :unsupported_operation}, s}

  defp admit_effect10(s, run, call, tool) do
    call_id = call.tool_call_id
    execution = s.record["execution"]
    canonical = ToolEvidence.effect_id(run.run_id, run.model_request_id, call_id)
    id = Retry.active_id(execution, canonical)
    target = target10(run, call_id)

    case Retry.incoming(execution, id) do
      nil ->
        write10(s, "begin_effect", target)

      plan ->
        original =
          ToolEvidence.usage_id(
            run.run_id,
            run.model_request_id,
            call_id,
            plan["original_effect_id"]
          )

        attempt = ToolEvidence.usage_id(run.run_id, run.model_request_id, call_id, id)

        with :ok <- Effects.tool_retry_allowed(tool, plan),
             :ok <- ExecutionScope.admit_retry_tool(run.execution_scope, id, run.model_request_id),
             :ok <- ExecutionScope.retain_uncertain_tool_usage(run.execution_scope, original) do
          case write10(s, "begin_effect", target) do
            {:ok, next} -> {{:allow, attempt}, next}
            other -> other
          end
        else
          error -> {error, s}
        end
    end
  end

  defp failed10({owner, _}, %{owner: owner, workers: workers} = s)
       when map_size(workers) == 0 do
    if Frame.call_fatal_closable10?(s.record) do
      {reply, next} = write10(s, "finish", %{"elapsed_ms" => Checkpoints.elapsed(s)})
      {:reply, reply, next}
    else
      # No error string authorizes a terminal write. Ambiguous effects/control
      # retain their exact checkpoint for explicit administrative recovery.
      {:reply, :ok, s}
    end
  end

  defp failed10(_, s), do: {:reply, :ok, s}

  defp step_owner10?(s, attempt, step, owner) do
    attempt === s.record["execution"]["attempt_id"] and
      case root10(s)["frame_version"] do
        10 ->
          owner == s.owner

        11 ->
          identity = {attempt, "branch:" <> step, nil, nil, :branch}
          match?(%{pid: ^owner, done: false, down: false}, s.workers[identity])
      end
  end

  defp reject_request10(s, run_id, reason) do
    root = root10(s)
    node = root["children"][run_id]
    frame = node["frame"]

    payload =
      cond do
        reason === {:max_steps_exceeded, frame["limits"]["max_steps"]} ->
          %{"node_id" => run_id}

        cause = ToolEvidence.admission_cause(reason) ->
          %{"node_id" => run_id, "admission" => cause}

        true ->
          nil
      end

    if not is_nil(payload) and is_nil(root["frontier"]["fatal"]) and
         node["link"]["kind"] == "step" and
         node["status"] == "running" and frame["cursor"] == "request" and
         Owner.drained10(s, run_id) == :ok do
      payload =
        if root["frame_version"] == 10 and s.workers == %{},
          do: Map.put(payload, "elapsed_ms", Checkpoints.elapsed(s)),
          else: payload

      write10(s, "node_fail", payload)
    else
      {:ok, s}
    end
  end

  # Frame10/11 certify every model request of a node against its canonical
  # history plus any journal-backed Plan reminder. The node also shares
  # one tools and settings binding across all its requests.
  defp request_binding10(run, s) do
    frame = Frame.node(root10(s), run.run_id)
    retry = Retry.model_plan(s.record["execution"], frame)

    earlier? =
      Enum.any?(s.record["execution"]["effects"], fn {_, e} ->
        e["intent"]["kind"] == "model" and e["intent"]["payload"]["run_id"] == run.run_id
      end)

    with :ok <- ExAgent.Continuation.PlanProjection.check_live(run),
         true <-
           run.params.idempotency_key === get_in(retry, ["plan", "idempotency_key"]) or
             {:error, :retry_payload_changed} do
      if earlier? do
        settings = Map.from_struct(run.settings) |> Map.delete(:timeout)

        with {:ok, tools} <-
               Frame.inventory(Map.values(run.prepared_tools), frame["selected_tools"]),
             {:ok, settings} <- ExAgent.Tool.JSON.normalize(settings) do
          if tools === frame["selected_tools"] and settings === frame["settings"],
            do: :ok,
            else: ExAgent.Continuation.Capabilities.reject(:request_change)
        end
      else
        :ok
      end
    end
  end

  defp reviewer_denied10?(record, run, call_id, binding) do
    approval =
      get_in(record, [
        "execution",
        "progress",
        "approvals",
        Effects.effect_id(run, "approval", call_id)
      ])

    Approval.denied?(approval) and
      Map.take(approval, ~w(tool_name args schema_hash)) ===
        Map.take(binding || %{}, ~w(tool_name args schema_hash))
  end
end
