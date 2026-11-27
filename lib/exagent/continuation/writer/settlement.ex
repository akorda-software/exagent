defmodule ExAgent.Continuation.Writer.Settlement do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Retention}

  alias ExAgent.Continuation.{
    Approval,
    Budget,
    FailureEvidence,
    Frame,
    GuardrailEvidence,
    Outcome,
    Record,
    Retry
  }

  alias ExAgent.Continuation.Writer.{Checkpoints, Delegation, Effects}
  alias ExAgent.Message.Part
  alias ExAgent.Observability.OpenTelemetry

  def fail_turn(s, run) do
    with %{"execution" => %{"state" => "claimed"} = execution} <- s.record,
         true <-
           is_nil(s.checkpoint.pending) and GuardrailEvidence.can_settle_failed_turn?(execution),
         {:ok, progress} <- Checkpoints.frame_progress(s, run, "finish") do
      {reply, next} = close_failed_turn(s, run, Map.put(progress, "turn_failure", "settled"))
      {:reply, reply, next}
    else
      _ -> {:reply, :ok, s}
    end
  end

  def pause(s, run, parts) do
    with {:ok, progress} <- Checkpoints.frame_progress(s, run, "batch") do
      frame =
        Enum.reduce(parts, Frame.node(progress["runtime"], run.run_id), fn
          %{status: status}, f when status in [:pending, :deferred] -> f
          part, f -> Frame.put_outcome(f, part)
        end)

      approvals =
        Enum.reduce(s.pending, Map.get(progress, "approvals", %{}), fn {id, binding}, acc ->
          {:ok, approval} =
            Approval.new(Map.put(binding, "requested_revision", s.record["revision"] + 1))

          Map.put(acc, id, approval)
        end)

      runtime = Frame.put_node(progress["runtime"], run.run_id, frame)

      progress = Map.put(progress, "runtime", runtime)

      # A batch of deferred calls alone adds no approval collection.
      progress =
        if run.parent_run_id != nil or approvals == %{},
          do: progress,
          else: Map.put(progress, "approvals", approvals)

      {operation, progress} =
        if run.parent_run_id do
          {"checkpoint",
           put_in(progress, ["runtime", "children", run.run_id, "status"], "paused")}
        else
          progress =
            if limit = s.config[:max_checkpoint_bytes],
              do: Map.put(progress, "checkpoint_command_limit", limit),
              else: Map.delete(progress, "checkpoint_command_limit")

          {"pause", Budget.refund(progress, Checkpoints.elapsed(s))}
        end

      {reply, s} =
        if operation == "pause" and
             Enum.any?(Map.get(runtime, "children", %{}), fn {_, c} ->
               c["status"] == "running"
             end),
           do: {{:error, :continuation_tree_not_quiescent}, s},
           else: write_pause_node(s, run, operation, progress)

      reply =
        case reply do
          {:ok, _} -> {:ok, Checkpoints.ref(s.record, s.config)}
          error -> error
        end

      {:reply, reply, s}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def settle(s, run, parts, controls) do
    result =
      Enum.reduce_while(Enum.zip(parts, controls), {:ok, s, %{}, nil}, fn
        {%{status: status}, _}, acc when status in [:pending, :deferred] ->
          {:cont, acc}

        {part, control}, {:ok, current, replacements, error} ->
          {checked, control, cert, check_error} =
            guardrail_settlement(current, run, part, control)

          replacements =
            if checked === part,
              do: replacements,
              else: Map.put(replacements, part.tool_call_id, checked)

          case settle_part(current, run, checked, {control, cert}) do
            {:ok, next} ->
              {:cont, {:ok, next, replacements, error || check_error}}

            {:retained, retained, reason, next} ->
              {:cont,
               {:ok, next, Map.put(replacements, part.tool_call_id, retained), error || reason}}

            {:error, reason, next} ->
              {:halt, {:error, reason, next, replacements}}
          end
      end)

    case result do
      {:ok, s, replacements, error} ->
        {:reply, {:settled, Enum.map(parts, &Map.get(replacements, &1.tool_call_id, &1)), error},
         s}

      {:error, reason, s, replacements} ->
        {:reply, {:settled, Enum.map(parts, &Map.get(replacements, &1.tool_call_id, &1)), reason},
         s}
    end
  end

  def guardrail_failed(s, run, {:stream, cert}) do
    progress = s.record["execution"]["progress"]
    frame = progress["runtime"]
    terminal = %{"stream" => cert, "request_id" => run.model_request_id}

    with {:ok, scope} <- ExecutionScope.export_tree(s.scope) do
      frame = frame |> Map.put("cursor", "finish") |> Frame.with_scope(scope)
      progress = Map.put(%{progress | "runtime" => frame}, "guardrail_terminal", terminal)
      {reply, s} = close_failed_turn(s, run, progress)
      {:reply, reply, s}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def guardrail_failed(s, run, verdict) do
    execution = s.record["execution"]

    terminal =
      case verdict do
        :tool ->
          GuardrailEvidence.tool_failure(execution, run.run_id, run.model_request_id)

        :handoff_input ->
          GuardrailEvidence.handoff_input_terminal(execution)

        %{} ->
          GuardrailEvidence.output_terminal(execution, verdict)
      end

    # Another call can already be in flight when a guard trips. Preserve its
    # reconciliation or deferral path before closing this rejected turn.
    if terminal && not Record.unresolved?(execution) &&
         ExAgent.Continuation.Deferral.count(execution) == 0 do
      with {:ok, progress} <- Checkpoints.frame_progress(s, run, "finish") do
        {reply, s} = close_failed_turn(s, run, Map.put(progress, "guardrail_terminal", terminal))
        {:reply, reply, s}
      else
        {:error, reason} -> {:reply, {:error, reason}, s}
      end
    else
      {:reply, :ok, s}
    end
  end

  def finish(s, run, output) do
    with {:ok, progress} <- Checkpoints.frame_progress(s, run, "finish") do
      if run.parent_run_id do
        Delegation.finish_child(s, run, progress, output)
      else
        progress = Budget.refund(progress, Checkpoints.elapsed(s))

        progress =
          if verdict = run.output_guardrail_verdict do
            terminal = GuardrailEvidence.output_terminal(s.record["execution"], verdict)
            Map.put(progress, "guardrail_terminal", terminal)
          else
            progress
          end

        progress =
          if s.config[:job_result],
            do: Map.put(progress, "job_result", output),
            else: progress

        {reply, s} =
          Checkpoints.write_node(
            s,
            run,
            "finish",
            Checkpoints.worker(s, %{
              "snapshot" => Checkpoints.capture_snapshot(run, s, {:accepted, output}),
              "progress" => progress
            })
          )

        {:reply, Checkpoints.ok(reply), s}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  defp settle_part(%{record: %{"execution" => %{"state" => state}}} = s, _, _, _)
       when state != "claimed",
       do: {:error, :execution_not_claimed, s}

  defp settle_part(s, run, part, {control, cert}) do
    case Frame.child_for(
           s.record["execution"]["progress"]["runtime"],
           run.run_id,
           run.model_request_id,
           part.tool_call_id
         ) do
      nil ->
        settle_tool_part(s, run, part, control, cert)

      {id, _} ->
        case Delegation.delegation_outcome(s, run, part, id, "final") do
          {:reply, :ok, next} -> {:ok, next}
          {:reply, {:error, reason}, next} -> {:error, reason, next}
        end
    end
  end

  def settle_tool_part(s, run, part, control, cert) do
    effect_id =
      Retry.active_id(s.record["execution"], Effects.effect_id(run, "tool", part.tool_call_id))

    previous = s.record["execution"]["effects"][effect_id]

    {:ok, scope} =
      Frame.export_scope(s.scope, s.record["execution"]["progress"]["runtime"])

    frame =
      s.record["execution"]["progress"]["runtime"]
      |> Frame.put_outcome(run.run_id, part)
      |> Frame.with_scope(scope)

    progress = Map.put(s.record["execution"]["progress"], "runtime", frame)

    payload =
      Checkpoints.worker(s, %{
        "effect_id" => effect_id,
        "snapshot" => Checkpoints.snapshot(run, s),
        "progress" => progress
      })

    result =
      case previous do
        nil ->
          if Retry.incoming(s.record["execution"], effect_id) do
            {{:error, :retry_not_dispatched}, s}
          else
            call = Effects.original_call(run, part.tool_call_id)
            {:ok, call_hash} = Outcome.call_hash(call)
            {:ok, outcome} = Outcome.new(part, "final")
            outcome = outcome |> Outcome.with_control(control) |> Outcome.with_guardrail(cert)

            intent = %{
              "kind" => "tool",
              "call_id" => part.tool_call_id,
              "payload" => %{
                "tool_name" => part.tool_name,
                "call_hash" => call_hash,
                "schema_hash" => Frame.node(frame, run.run_id)["selected_tools"][part.tool_name],
                "phase" => "pre_dispatch",
                "effect" =>
                  Atom.to_string((run.prepared_tools[part.tool_name] || %ExAgent.Tool{}).effect)
              }
            }

            intent =
              if cert do
                Map.update!(
                  intent,
                  "payload",
                  &Map.merge(&1, %{
                    "run_id" => run.run_id,
                    "model_request_id" => run.model_request_id
                  })
                )
              else
                intent
              end

            resolved_payload = Map.merge(payload, %{"intent" => intent, "outcome" => outcome})

            case Checkpoints.tool_command_capacity(s, "resolve_call", resolved_payload) do
              {:ok, reserved} -> Checkpoints.write(reserved, "resolve_call", resolved_payload)
              {:error, reason} -> {{:error, reason}, s}
            end
          end

        %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "raw"} = data}} ->
          {:ok, outcome} = Outcome.new(part, "final", data["raw_hash"])
          outcome = outcome |> Outcome.with_control(control) |> Outcome.with_guardrail(cert)
          final_payload = Map.put(payload, "outcome", outcome)

          case Checkpoints.tool_command_capacity(s, "finalize_call", final_payload) do
            {:ok, s} ->
              Checkpoints.write(s, "finalize_call", final_payload)

            {:error, reason} ->
              retained = %{
                part
                | content: nil,
                  payload_omitted:
                    Retention.marker(
                      :checkpoint,
                      Retention.bytes(part),
                      Checkpoints.checkpoint_limit(s)
                    )
              }

              {:ok, outcome} = Outcome.new(retained, "final", data["raw_hash"])

              cert =
                if cert && cert["decision"] == "allow",
                  do: %{cert | "decision" => "omitted"},
                  else: cert

              outcome =
                outcome
                |> Outcome.with_control(if(control, do: {false, reason}))
                |> Outcome.with_guardrail(cert)

              progress =
                Map.update!(progress, "runtime", &Frame.put_outcome(&1, run.run_id, retained))

              retained_payload = %{
                final_payload
                | "outcome" => outcome,
                  "progress" => progress
              }

              {reply, next} =
                case Checkpoints.tool_command_capacity(s, "finalize_call", retained_payload) do
                  {:ok, reserved} ->
                    Checkpoints.write(reserved, "finalize_call", retained_payload)

                  {:error, reason} ->
                    {{:error, reason}, s}
                end

              case reply do
                {:ok, _} -> {{:retained, retained, reason}, next}
                other -> {other, next}
              end
          end

        %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "final"} = data}} ->
          if Outcome.hash(part) == {:ok, data["result_hash"]},
            do: {{:ok, nil}, s},
            else: {{:error, :continuation_outcome_mismatch}, s}

        _ ->
          {{:error, :execution_uncertain}, s}
      end

    case result do
      {{:ok, _}, next} -> {:ok, next}
      {{:retained, retained, reason}, next} -> {:retained, retained, reason, next}
      {{:error, reason}, next} -> {:error, reason, next}
    end
  end

  defp guardrail_settlement(s, run, part, control) do
    cert = s.guardrail_checks[{run.run_id, run.model_request_id, part.tool_call_id}]
    frame = Frame.node(s.record["execution"]["progress"]["runtime"], run.run_id)
    data = Effects.frame3_effect(s.record, frame, part.tool_call_id)["outcome"]["data"]

    cond do
      not is_nil(cert) ->
        {part, control, cert, nil}

      data["phase"] == "raw" and GuardrailEvidence.active?(run, :tool_output) ->
        cert = GuardrailEvidence.unchecked_return(run, part, data["raw_hash"])
        reason = GuardrailEvidence.failure(cert)
        {Part.ToolReturn.withhold(part), {false, reason || elem(control, 1)}, cert, reason}

      true ->
        {part, if(run.handoff_journal, do: control), nil, nil}
    end
  end

  defp write_pause_node(s, run, operation, progress) do
    data = %{"snapshot" => Checkpoints.snapshot(run, s), "progress" => progress}

    data =
      if operation == "pause",
        do: Checkpoints.with_pause_trace(data, OpenTelemetry.pause_trace(run.trace_context)),
        else: data

    Checkpoints.write_node(s, run, operation, Checkpoints.worker(s, data))
  end

  defp close_failed_turn(s, run, progress) do
    progress = Budget.refund(progress, Checkpoints.elapsed(s))
    history = Enum.take(ExAgent.Run.Handoff.messages(run), ExAgent.Run.Handoff.origin_index(run))
    snapshot = Checkpoints.capture_snapshot(%{run | messages: history, handoff_history: nil}, s)
    payload = Checkpoints.worker(s, %{"snapshot" => snapshot, "progress" => progress})
    payload = retain_failure_evidence(s, payload)

    {reply, s} = Checkpoints.write(s, "finish", payload)

    {Checkpoints.ok(reply), s}
  end

  defp retain_failure_evidence(%{config: %{retain_failed_turn: true}} = s, payload) do
    with %{} = evidence <- FailureEvidence.capture(s.record, payload["progress"]),
         enriched = put_in(payload, ["progress", "failure_evidence"], evidence),
         :ok <- Checkpoints.command_capacity(s, "finish", enriched) do
      enriched
    else
      _ -> payload
    end
  end

  defp retain_failure_evidence(_, payload), do: payload
end
