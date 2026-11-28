defmodule ExAgent.Continuation.Writer.Effects do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Message, Retention}

  alias ExAgent.Continuation.{
    Approval,
    Checkpoint,
    Deferral,
    Frame,
    GuardrailEvidence,
    HandoffJournal,
    Outcome,
    OutcomeReservation,
    Record,
    RequestData,
    Retry,
    ToolEvidence,
    Writer
  }

  alias ExAgent.Continuation.Writer.{Checkpoints, Delegation, Owner, Settlement}
  alias ExAgent.Run.ToolBudget
  alias ExAgent.MCP.Input, as: MCPInput

  def admit_tool(pid, state, tool_call, tool, edited, certificate) do
    request = {:admit, state, tool_call, tool, edited, certificate, false}

    case Owner.call(pid, request) do
      :reserve_tool_budget ->
        # Keep adapter IO in the tool worker. The writer checks the same
        # authority and durable binding again before journaling the intent.
        case ToolBudget.reserve(tool, state, tool_call) do
          {:ok, hold} ->
            case Owner.call(pid, put_elem(request, 6, true)) do
              :allow ->
                {:budget_reserved, :allow, hold}

              {:allow, _} = allowed ->
                {:budget_reserved, allowed, hold}

              {:allow, _, _} = allowed ->
                {:budget_reserved, allowed, hold}

              refused ->
                ToolBudget.release(hold)
                refused
            end

          {:error, reason} ->
            {:budget_refused, reason}
        end

      result ->
        result
    end
  end

  def interrupted_tool(s, run, request, call_id) do
    execution = s.record["execution"]
    effect_id = Retry.active_id(execution, ToolEvidence.effect_id(run, request, call_id))

    case execution["effects"][effect_id] do
      %{"state" => "running", "intent" => %{"kind" => "tool", "payload" => payload}} ->
        if payload["phase"] == "dispatch" and ToolEvidence.effect_class(payload) == :write,
          do: {:reply, :ok, %{s | interrupted_tool: effect_id}},
          else: {:reply, :ok, s}

      _ ->
        {:reply, :ok, s}
    end
  end

  def release_interrupted_tool(s, id) do
    # A structural owner can share the writer with sibling branches. Keep
    # their ability to acknowledge in-flight effects until the owner closes.
    if Enum.all?(s.workers, fn {_, worker} -> worker.down end) and
         s.record["execution"]["state"] == "claimed" and
         s.record["execution"]["effects"][id]["state"] == "running" do
      {reply, next} =
        Checkpoints.write(s, "tool_interrupted", Checkpoints.worker(s, %{"effect_id" => id}))

      {:reply, Checkpoints.ok(reply), next}
    else
      {:reply, :ok, s}
    end
  end

  def saved(s, run_id, id) do
    node = Frame.node(s.record["execution"]["progress"]["runtime"], run_id)
    {:reply, saved_outcome(s.record, node, id), s}
  end

  def model_begin(s, run) do
    with :ok <- admit_request(run),
         {:ok, progress} <- Checkpoints.frame_progress(s, run, "request"),
         {:ok, request_data} <-
           RequestData.capture(
             run,
             Frame.node(progress["runtime"], run.run_id),
             Delegation.node_config(s, run.run_id)
           ),
         id = effect_id(run, "model", run.model_request_id),
         intent = %{
           "kind" => "model",
           "call_id" => run.model_request_id,
           "payload" => %{
             "phase" => "model_dispatch",
             "run_id" => run.run_id,
             "step" => run.run_step,
             "history_index" => length(ExAgent.Run.Handoff.messages(run)),
             "request_data" => request_data
           }
         },
         {:ok, intent} <- retry_intent(s, id, intent, run.params.idempotency_key),
         {:ok, s} <-
           begin_effect(s, id, intent, %{
             "snapshot" => Checkpoints.snapshot(run, s),
             "progress" => progress
           }) do
      # Compact with the committed journal after unwinding the call.
      {:reply, :ok, %{s | guardrail_checks: %{}}, :hibernate}
    else
      {:request_refused, _} = refusal -> {:reply, refusal, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
      {:error, reason, s} -> {:reply, {:error, reason}, s, :hibernate}
    end
  end

  def model_done(s, run, response_json) do
    save_model(s, run, response_json, List.last(run.messages), run, "response")
  end

  def model_retry(s, run, response_json, response) do
    next = %{run | model_request_id: nil, tool_return_bytes: run.max_payload_bytes}

    case run.continuation_frame do
      %{"cursor" => "response"} ->
        # An explicitly reconciled model receipt is already confirmed.
        case Checkpoints.checkpoint(s, next, "request") do
          {:ok, s} -> {:reply, :ok, s}
          {:error, reason, s} -> {:reply, {:error, reason}, s}
        end

      _ ->
        # Confirm the model receipt and advance its retry history in the same CAS.
        save_model(s, run, response_json, response, next, "request")
    end
  end

  defp save_model(s, run, response_json, response, checkpoint, cursor) do
    case Checkpoints.frame_progress(s, checkpoint, cursor) do
      {:ok, progress} ->
        payload =
          Checkpoints.worker(s, %{
            "effect_id" => effect_id(run, "model", run.model_request_id),
            "outcome" =>
              Outcome.model(
                response_json,
                Frame.node(progress["runtime"], run.run_id)["model_data"]
              ),
            "snapshot" => Checkpoints.snapshot(checkpoint, s),
            "progress" => progress
          })

        case Checkpoints.outcome_capacity(s, payload) do
          :ok ->
            {reply, s} = Checkpoints.write(s, "outcome", payload)
            {:reply, Checkpoints.ok(reply), s}

          {:error, reason} ->
            model_without_frame(s, run, response, reason)
        end

      {:error, reason} ->
        model_without_frame(s, run, response, reason)
    end
  end

  def batch(s, run) do
    result =
      with :ok <-
             ExecutionScope.admit_tools(
               run.execution_scope,
               run.model_request_id,
               length(Message.Response.tool_calls(List.last(run.messages)))
             ) do
        Checkpoints.checkpoint(s, run, "batch")
      end

    case result do
      {:ok, s} -> {:reply, :ok, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
      {:error, reason, s} -> {:reply, {:error, reason}, s}
    end
  end

  # A persisted decision binds the call whatever the current policy says,
  # because the journal accepts a dispatch only for approved arguments: a denial
  # resolves the call without an effect and an edit dispatches the reviewer's
  # arguments, compared by canonical bytes after the loop revalidates them.
  def admit(s, run, call, tool, edited, certificate, reserved?) do
    budget = ExecutionScope.check_reserved_tools(run.execution_scope, run.model_request_id)
    {action, rule} = ExecutionScope.decision(run.execution_scope, tool, call.args)
    approval_id = effect_id(run, "approval", call.tool_call_id)
    previous = get_in(s.record, ["execution", "progress", "approvals", approval_id])
    frame = Frame.node(s.record["execution"]["progress"]["runtime"], run.run_id)
    guardrail_binding = GuardrailEvidence.active_binding(frame)
    {:ok, schema_hash} = Frame.fingerprint(tool, frame["selected_tools"][tool.name])
    {:ok, args} = ExAgent.Tool.JSON.normalize(call.args)

    binding = %{
      "id" => approval_id,
      "run_id" => run.run_id,
      "call_id" => call.tool_call_id,
      "tool_name" => call.tool_name,
      "args" => args,
      "schema_hash" => schema_hash,
      "definition" => Delegation.node_config(s, run.run_id).definition,
      "policy" => Delegation.node_config(s, run.run_id).policy
    }

    cond do
      match?({:error, _}, budget) ->
        {:reply, budget, s}

      guardrail_stopped?(s, run) ->
        {:reply, :guardrail_stopped, s}

      action == :deny ->
        {:reply, :deny, s}

      previous && not Approval.matches_binding?(previous, binding) ->
        {:reply, {:error, :approval_payload_changed}, s}

      is_map(previous) and Approval.denied?(previous) ->
        {:reply, {:denied, Approval.denial_message(previous)}, s}

      action == :ask and not (is_map(previous) and Approval.approved?(previous)) ->
        pending = Map.put(s.pending, approval_id, Approval.bind_rule(binding, rule))
        {:reply, :pending, %{s | pending: pending}}

      is_map(previous) and Approval.edited?(previous) and is_nil(edited) ->
        {:reply, {:edit, Approval.approved_args(previous)}, s}

      not edited_matches?(previous, edited) ->
        {:reply, {:error, :approval_payload_changed}, s}

      not is_nil(edited) and
          not ExecutionScope.permits_edit?(run.execution_scope, call.tool_name, call.args, edited) ->
        {:reply, :deny, s}

      GuardrailEvidence.stage?(guardrail_binding, :tool_input) and is_nil(certificate) ->
        {:reply, {:check_guardrail, effective_args(previous, args)}, s}

      GuardrailEvidence.stage?(guardrail_binding, :tool_input) and
          not GuardrailEvidence.argument_certificate?(
            certificate,
            guardrail_binding,
            effective_args(previous, args)
          ) ->
        {:reply, {:error, :invalid_continuation_guardrail_evidence}, s}

      not is_nil(GuardrailEvidence.failure(certificate)) ->
        {:reply, :guardrail_rejected, put_guardrail_check(s, run, call.tool_call_id, certificate)}

      error = stub_admission_error(run, tool) ->
        {:reply, error, s}

      match?({:error, _}, schema = Deferral.preflight_tool(s.config.store, tool)) ->
        {:reply, schema, s}

      not is_nil(tool.delegation) ->
        args = effective_args(previous, args)

        case Frame.child_for(
               s.record["execution"]["progress"]["runtime"],
               run.run_id,
               run.model_request_id,
               call.tool_call_id
             ) do
          nil ->
            {:reply, :allow, s}

          {_, child} ->
            if Record.digest(child["call"]["args"]) == Record.digest(args) and
                 child["call"]["schema_hash"] == schema_hash,
               do: {:reply, :allow, s},
               else: {:reply, {:error, :continuation_delegation_mismatch}, s}
        end

      not reserved? and ToolBudget.required?(tool, run) and
          is_nil(HandoffJournal.target(run, tool.name)) ->
        {:reply, :reserve_tool_budget, s}

      true ->
        controls =
          ToolEvidence.dispatch_controls(
            ToolEvidence.controls(tool),
            run.run_id,
            run.model_request_id,
            call.tool_call_id
          )

        controls =
          if tool.effect == :read or tool.reconcile do
            {:ok, descriptor} = Frame.fingerprint_data(tool, schema_hash)
            Map.put(controls, "effect_descriptor", descriptor)
          else
            controls
          end

        intent = %{
          "kind" => "tool",
          "call_id" => call.tool_call_id,
          "payload" =>
            Map.merge(controls, %{
              "tool_name" => call.tool_name,
              "args" => effective_args(previous, args),
              "schema_hash" => schema_hash,
              "run_id" => run.run_id,
              "model_request_id" => run.model_request_id
            })
        }

        {:ok, original_hash} = Outcome.call_hash(original_call(run, call.tool_call_id))

        intent =
          intent
          |> put_in(["payload", "call_hash"], original_hash)
          |> put_in(["payload", "phase"], "dispatch")

        intent =
          if certificate,
            do: put_in(intent, ["payload", "guardrail_input"], certificate),
            else: intent

        intent =
          if target = HandoffJournal.target(run, tool.name),
            do: put_in(intent, ["payload", "handoff_target"], target),
            else: intent

        intent =
          if ExAgent.Sandbox.Binding.effect?(tool.execution_binding),
            do: put_in(intent, ["payload", "reconcile_only"], true),
            else: intent

        intent =
          if MCPInput.tool?(tool),
            do: put_in(intent, ["payload", "mcp_input"], tool.execution_binding),
            else: intent

        # Reconciliation has no live tool definition. The intent carries the
        # declared schema of the success value the host may later attest.
        intent =
          if is_nil(tool.result_schema) do
            intent
          else
            {:ok, schema} = ExAgent.Tool.JSON.normalize(tool.result_schema)
            put_in(intent, ["payload", "result_schema"], schema)
          end

        id = Retry.active_id(s.record["execution"], effect_id(run, "tool", call.tool_call_id))

        case admit_tool_attempt(s, run, id, intent, tool) do
          {:ok, s, nil} -> {:reply, :allow, s, :hibernate}
          {:ok, s, key} -> {:reply, {:allow, key, id}, s, :hibernate}
          {:error, reason, s} -> {:reply, {:error, reason}, s, :hibernate}
        end
    end
  end

  def tool_output_checked(s, run, id, certificate) do
    case frame3_effect(
           s.record,
           Frame.node(s.record["execution"]["progress"]["runtime"], run.run_id),
           id
         ) do
      %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "raw"}}} ->
        {:reply, :ok, put_guardrail_check(s, run, id, certificate)}

      _ ->
        {:reply, {:error, :invalid_continuation_guardrail_evidence}, s}
    end
  end

  def observed_outcome(s, run, part, input) do
    active = Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id))

    identity =
      if active == effect_id(run, "tool", part.tool_call_id),
        do: {run.model_request_id, part.tool_call_id},
        else: {run.model_request_id, part.tool_call_id, active}

    tool = run.prepared_tools[part.tool_name]

    if part.status == :deferred and is_nil(input) and not is_nil(tool) and
         ToolBudget.required?(tool, run) do
      ExecutionScope.retain_uncertain_tool_usage(run.execution_scope, identity)
    else
      ExecutionScope.contribute(run.execution_scope, identity, input)
    end

    Writer.handle_call({:outcome, run, part}, nil, s)
  end

  def outcome(s, run, part) do
    case Frame.child_for(
           s.record["execution"]["progress"]["runtime"],
           run.run_id,
           run.model_request_id,
           part.tool_call_id
         ) do
      nil -> Writer.handle_call({:tool_outcome, run, part}, nil, s)
      {id, _} -> Delegation.delegation_outcome(s, run, part, id, "raw")
    end
  end

  # The callable returned `{:defer, ...}`: its effect is confirmed as deferred,
  # with no frame outcome, so the batch pauses and the call is never re-invoked.
  def tool_outcome(s, run, %{status: :deferred} = part) do
    {:ok, outcome} = Outcome.deferred(part.content)
    progress = s.record["execution"]["progress"]

    with {:ok, scope} <- Frame.export_scope(s.scope, progress["runtime"]),
         runtime = Frame.with_scope(progress["runtime"], scope),
         payload =
           Checkpoints.worker(s, %{
             "effect_id" =>
               Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id)),
             "outcome" => outcome,
             "snapshot" => s.record["snapshot"],
             "progress" => %{progress | "runtime" => runtime}
           }),
         {:ok, s} <- Checkpoints.tool_command_capacity(s, "outcome", payload) do
      {reply, s} = Checkpoints.write(s, "outcome", payload)
      {:reply, Checkpoints.ok(reply), s}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, s}
    end
  end

  # An argument-dependent delegate can be refused after building its
  # definition but before it has a child node or a dispatch intent.
  def tool_outcome(s, run, %{status: :not_executed} = part) do
    case Settlement.settle_tool_part(s, run, part, nil, nil) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, reason, next} -> {:reply, {:error, reason}, next}
    end
  end

  def tool_outcome(s, run, part) do
    progress = s.record["execution"]["progress"]

    with {:ok, scope} <- Frame.export_scope(s.scope, progress["runtime"]) do
      {:ok, outcome} = Outcome.new(part)
      frame = Frame.put_outcome(progress["runtime"], run.run_id, part) |> Frame.with_scope(scope)
      progress = Map.put(progress, "runtime", frame)

      payload =
        Checkpoints.worker(s, %{
          "effect_id" =>
            Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id)),
          "outcome" => outcome,
          "snapshot" => s.record["snapshot"],
          "progress" => progress
        })

      case Checkpoints.tool_command_capacity(s, "outcome", payload) do
        {:ok, s} ->
          {reply, s} = Checkpoints.write(s, "outcome", payload)
          {:reply, Checkpoints.ok(reply), s}

        {:error, reason} ->
          bytes = Retention.bytes(part)

          if bytes <= Retention.max_measurement() do
            omitted = %{
              part
              | content: nil,
                payload_omitted:
                  Retention.marker(:checkpoint, bytes, Checkpoints.checkpoint_limit(s))
            }

            frame =
              s.record["execution"]["progress"]["runtime"]
              |> Frame.put_outcome(run.run_id, omitted)
              |> Frame.with_scope(scope)

            progress = Map.put(s.record["execution"]["progress"], "runtime", frame)
            {:ok, omitted_outcome} = Outcome.new(omitted)
            payload = %{payload | "progress" => progress, "outcome" => omitted_outcome}

            {reply, s} =
              case Checkpoints.tool_command_capacity(s, "outcome", payload) do
                {:ok, reserved} -> Checkpoints.write(reserved, "outcome", payload)
                {:error, reason} -> {{:error, reason}, s}
              end

            reply =
              case reply do
                {:ok, _} -> {:omitted, omitted, reason}
                error -> error
              end

            {:reply, reply, s}
          else
            # Preserve the known effect even outside the validated measurement
            # domain. The absent frame outcome explicitly blocks future resume.
            payload = %{payload | "progress" => s.record["execution"]["progress"]}
            {reply, s} = Checkpoints.write(s, "outcome", payload)

            error =
              case reply do
                {:ok, _} -> {:error, :checkpoint_measurement_out_of_domain}
                other -> other
              end

            {:reply, error, s}
          end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def handoff(s, run, target, call, input) do
    previous = s.record["execution"]["progress"]["runtime"]

    with true <- is_nil(run.parent_run_id),
         {:ok, frame} <- Frame.capture(run, s.config, "request"),
         {:ok, view} <- ExAgent.Tool.JSON.normalize(run.prompt),
         payload =
           Checkpoints.worker(s, %{
             "frame" => %{frame | "permissions" => previous["permissions"]},
             "snapshot" => Checkpoints.snapshot(run, s),
             "target" => target,
             "call_id" => call,
             "view" => view
           }),
         payload =
           if(is_nil(input), do: payload, else: Map.put(payload, "input_guardrail", input)),
         :ok <- Checkpoints.command_capacity(s, "handoff", payload) do
      {reply, next} = Checkpoints.write(s, "handoff", payload)

      reply =
        case reply do
          {:ok, %{replayed: false}} ->
            {:ok, get_in(next.record, ~w(execution progress runtime handoff))}

          {:ok, _} ->
            {:error, :stale_receipt}

          error ->
            error
        end

      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_continuation_handoff}, s}
    end
  end

  defp put_guardrail_check(s, run, id, certificate) do
    key = {run.run_id, run.model_request_id, id}
    %{s | guardrail_checks: Map.put(s.guardrail_checks, key, certificate)}
  end

  defp guardrail_stopped?(s, run) do
    run.continuation_guardrail_policy &&
      (Enum.any?(s.guardrail_checks, fn {{run_id, request, _}, cert} ->
         run.run_id == run_id and run.model_request_id == request and
           not is_nil(GuardrailEvidence.failure(cert))
       end) or
         not is_nil(
           GuardrailEvidence.tool_failure(s.record["execution"], run.run_id, run.model_request_id)
         ))
  end

  defp admit_tool_attempt(s, run, id, intent, tool) do
    case Retry.incoming(s.record["execution"], id) do
      nil ->
        case begin_effect(s, id, intent) do
          {:ok, next} -> {:ok, next, nil}
          error -> error
        end

      plan ->
        with :ok <- tool_retry_allowed(tool, plan),
             {:ok, intent} <- retry_intent(s, id, intent, plan["idempotency_key"]),
             original_usage_id =
               if(Retry.incoming(s.record["execution"], plan["original_effect_id"]),
                 do: {run.model_request_id, intent["call_id"], plan["original_effect_id"]},
                 else: {run.model_request_id, intent["call_id"]}
               ),
             :ok <- retain_retry_usage(run, plan, original_usage_id),
             :ok <- ExecutionScope.admit_retry_tool(run.execution_scope, id, run.model_request_id),
             {:ok, progress} <- Checkpoints.frame_progress(s, run, "batch"),
             {:ok, next} <-
               begin_effect(s, id, intent, %{
                 "snapshot" => Checkpoints.snapshot(run, s),
                 "progress" => progress
               }) do
          {:ok, next, plan["idempotency_key"]}
        else
          {:error, reason} -> {:error, reason, s}
          {:error, _, _} = error -> error
        end
    end
  end

  defp retain_retry_usage(_, %{"retry_version" => 2}, _), do: :ok

  defp retain_retry_usage(run, _, usage_id),
    do: ExecutionScope.retain_uncertain_tool_usage(run.execution_scope, usage_id)

  def tool_retry_allowed(tool, %{"retry_version" => 2}) do
    if MCPInput.tool?(tool), do: :ok, else: {:error, :retry_payload_changed}
  end

  def tool_retry_allowed(%{effect: :read}, %{"accept_duplicate_risk" => false}), do: :ok

  def tool_retry_allowed(_, %{"accept_duplicate_risk" => false}),
    do: {:error, :retry_payload_changed}

  def tool_retry_allowed(%{takes_ctx: true, execution_binding: binding}, _) do
    if ExAgent.Sandbox.Binding.effect?(binding), do: {:error, :invalid_effect_retry}, else: :ok
  end

  def tool_retry_allowed(_, _), do: {:error, :retry_tool_context_required}

  def original_call(run, id) do
    run.messages
    |> List.last()
    |> Message.Response.tool_calls()
    |> Enum.find(&(&1.tool_call_id == id))
  end

  def stub_admission_error(run, tool) do
    unless HandoffJournal.target(run, tool.name) do
      case ExAgent.Testing.admit(run.execution_scope.fixture, tool, true) do
        :ok -> nil
        error -> error
      end
    end
  end

  def admit_request(run) do
    case ExecutionScope.admit_request(run.execution_scope, run.model_request_id, run.model) do
      :ok -> :ok
      {:error, reason} -> {:request_refused, reason}
    end
  end

  # Only an edit decision admits revalidated arguments, and only its exact bytes.
  defp edited_matches?(previous, nil), do: not (is_map(previous) and Approval.edited?(previous))

  defp edited_matches?(previous, edited) do
    is_map(previous) and Approval.edited?(previous) and
      match?({:ok, _}, Record.canonical(edited)) and
      Record.canonical(edited) == Record.canonical(Approval.approved_args(previous))
  end

  defp effective_args(previous, args) do
    if is_map(previous) and Approval.edited?(previous),
      do: Approval.approved_args(previous),
      else: args
  end

  # After a crash, check raw results without replaying effects or hooks. A
  # host-supplied result can run its hooks on the first claim after supply.
  defp saved_outcome(record, node, id) do
    delegation =
      Frame.child_for(
        record["execution"]["progress"]["runtime"],
        node["run_id"],
        node["model_request_id"],
        id
      )

    case Frame.outcome(node, id) do
      %Message.Part.ToolReturn{} = part ->
        effect = frame3_effect(record, node, id)

        data =
          case delegation do
            {_, child} -> child["outcome"]["data"]
            nil -> effect["outcome"]["data"]
          end

        cond do
          Outcome.supplied?(data) and first_claim_after_supply?(record, data) ->
            {:supplied, part, effect["intent"]["payload"]["args"]}

          data["phase"] == "raw" ->
            {:raw, part}

          control = data["control"] ->
            reason =
              GuardrailEvidence.failure(data["guardrail"]) ||
                if control["fatal"] do
                  if data["guardrail"],
                    do: :continuation_guardrail_control_unconfirmed,
                    else: :continuation_handoff_batch_failed
                end

            {:settled, part, control["retry"], reason}

          true ->
            part
        end

      nil ->
        case delegation do
          {_, child} ->
            # Admission binds the prepared arguments that preceded a reviewer
            # edit. It checks the approved arguments against the child link.
            approval = saved_approval(record, node, id)
            {:delegation, approval["args"] || child["call"]["args"]}

          nil ->
            retry_args(record, node, id)
        end

      other ->
        other
    end
  end

  defp saved_approval(record, %{"run_id" => run, "model_request_id" => request}, call) do
    id = effect_id(%{run_id: run, model_request_id: request}, "approval", call)
    record["execution"]["progress"]["approvals"][id]
  end

  defp retry_args(record, %{"run_id" => run, "model_request_id" => request} = node, call) do
    execution = record["execution"]
    id = Retry.active_id(execution, ToolEvidence.effect_id(run, request, call))

    with %{"original_effect_id" => original} = plan <- Retry.incoming(execution, id),
         nil <- execution["effects"][id] do
      effect = execution["effects"][original]
      dispatched_args = effect["intent"]["payload"]["args"]
      reviewed = saved_approval(record, node, call)
      prepared_args = reviewed["args"] || dispatched_args

      case plan do
        %{"retry_version" => 2, "input_responses" => responses} ->
          {:retry, prepared_args, MCPInput.resume(effect["outcome"]["data"]["meta"], responses)}

        %{"accept_duplicate_risk" => false} ->
          {:retry, prepared_args, nil}

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp retry_args(_, _, _), do: nil

  def frame3_effect(%{"record_version" => 1} = record, %{"frame_version" => 3} = node, id) do
    {:ok, digest} = Record.digest([node["run_id"], node["model_request_id"], "tool", id])
    record["execution"]["effects"][Retry.active_id(record["execution"], "tool-" <> digest)]
  end

  def frame3_effect(_, _, _), do: nil

  defp first_claim_after_supply?(record, %{"supplied_revision" => revision}) do
    Enum.count(record["receipts"], fn {_, receipt} ->
      receipt["operation"] == "claim" and receipt["revision"] > revision
    end) == 1
  end

  defp first_claim_after_supply?(record, _legacy) do
    receipts = Map.values(record["receipts"])

    supplied =
      for %{"operation" => "supply_result", "revision" => revision} <- receipts, do: revision

    supplied != [] and
      Enum.count(receipts, &(&1["operation"] == "claim" and &1["revision"] > Enum.max(supplied))) ==
        1
  end

  defp begin_effect(s, effect_id, intent, frame_payload \\ %{}) do
    payload =
      Checkpoints.worker(
        s,
        Map.merge(%{"effect_id" => effect_id, "intent" => intent}, frame_payload)
      )

    command = Checkpoint.runtime_command(s.record["record_id"], "begin_effect", payload)

    key = {s.config.store.namespace, :agent, s.config.id}
    # Sizing is a projection of the last record. The Store validates time
    # again at the actual CAS before any external effect.
    now = s.record["updated_at"]

    {command, capacity} =
      Checkpoints.fit_accepted_rows(
        command,
        &OutcomeReservation.check(s.record, &1, key, Checkpoints.checkpoint_limit(s), now)
      )

    with :ok <- capacity do
      case Checkpoints.write_command(s, s.record["revision"], command) do
        {{:ok, %{replayed: false}}, s} -> {:ok, s}
        {{:ok, _}, s} -> {:error, :stale_receipt, s}
        {{:error, reason}, s} -> {:error, reason, s}
      end
    else
      {:error, reason} -> {:error, reason, s}
    end
  end

  defp retry_intent(s, id, intent, supplied_key) do
    case Retry.incoming(s.record["execution"], id) do
      nil ->
        cond do
          is_nil(supplied_key) ->
            {:ok, intent}

          Retry.key?(supplied_key) ->
            {:ok, put_in(intent, ["payload", "idempotency_key"], supplied_key)}

          true ->
            {:error, :invalid_idempotency_key}
        end

      plan ->
        original = s.record["execution"]["effects"][plan["original_effect_id"]]["intent"]

        match? =
          if intent["kind"] == "model",
            do: intent["payload"]["request_data"] === original["payload"]["request_data"],
            else: ToolEvidence.same_tool_intent?(intent["payload"], original["payload"])

        same_input? =
          plan["retry_version"] != 2 or
            intent["payload"]["mcp_input"] === original["payload"]["mcp_input"]

        if match? and same_input? and supplied_key === plan["idempotency_key"] do
          intent =
            if plan["retry_version"] == 2,
              do: put_in(intent, ["payload", "reconcile_only"], true),
              else: intent

          {:ok,
           Map.update!(
             intent,
             "payload",
             &Map.merge(&1, %{
               "retry_of" => plan["original_effect_id"],
               "idempotency_key" => supplied_key
             })
           )}
        else
          {:error, :retry_payload_changed}
        end
    end
  end

  defp model_without_frame(s, run, response, reason) do
    # The request returned successfully; retain that fact even if its continuation
    # cannot be represented. Omitted history blocks resume until explicit host
    # data recovery. No template substitution or repeat request is attempted.
    progress = s.record["execution"]["progress"]
    {:ok, scope} = Frame.export_scope(s.scope, progress["runtime"])
    progress = Map.update!(progress, "runtime", &Frame.with_scope(&1, scope))

    saved =
      if run.parent_run_id,
        do: progress["runtime"]["children"][run.run_id]["snapshot"],
        else: s.record["snapshot"]

    {:ok, previous} = Message.from_json(saved["message_history"])
    omitted = Retention.omit_response(response, Checkpoints.checkpoint_limit(s), :checkpoint)

    captured =
      Checkpoints.capture_snapshot(
        %{run | messages: previous ++ [omitted], handoff_history: nil},
        s
      )

    {snapshot, progress} =
      if run.parent_run_id,
        do:
          {s.record["snapshot"],
           put_in(progress, ["runtime", "children", run.run_id, "snapshot"], captured)},
        else: {captured, progress}

    payload =
      Checkpoints.worker(s, %{
        "effect_id" => effect_id(run, "model", run.model_request_id),
        "outcome" =>
          Outcome.model(omitted, Frame.node(progress["runtime"], run.run_id)["model_data"], false),
        "snapshot" => snapshot,
        "progress" => progress
      })

    {reply, s} = Checkpoints.write(s, "outcome", payload)

    {:reply,
     case(reply,
       do: (
         {:ok, _} -> {:error, reason}
         error -> error
       )
     ), s}
  end

  def effect_id(run, kind, call) do
    {:ok, digest} = Record.digest([run.run_id, run.model_request_id, kind, call])
    kind <> "-" <> digest
  end
end
