defmodule ExAgent.Continuation.Transition do
  @moduledoc false
  alias ExAgent.Message
  alias ExAgent.Continuation.Record

  alias ExAgent.Continuation.{
    Approval,
    Budget,
    Capabilities,
    Deferral,
    Outcome,
    Frame,
    GuardrailEvidence,
    HandoffJournal,
    JobAdmission,
    Lease,
    ModelRecovery,
    Retry,
    ToolEvidence,
    ToolRecovery
  }

  alias ExAgent.Tool.JSON
  alias ExAgent.Observability.OpenTelemetry

  @operations ~w(create create_cancelled start claim renew_lease release_claim job_refuse_request job_hold_request checkpoint node_checkpoint step_input step_output output_resolution output_consume tool_resolution delegation_outcome begin_effect outcome resolve_call finalize_call tool_interrupted recover reconcile reconcile_tool reconcile_model retry_effect acknowledge_history adopt finish expire cancel delete pause decide supply_result supply_input wake_timer reset_snapshot fence_admission batch_begin call_prepare call_prepared call_wait call_wrap call_settle call_reject node_attach node_suspend node_complete node_fail frontier_open batch_consume flow_select_begin flow_select flow_merge_begin flow_merge flow_branch_done flow_host_failed handoff commentary_consume)
  @command_fields ~w(record_id operation operation_id actor_id payload)

  # The adapter invokes this while holding its write boundary and supplies UTC ms.
  # A receipt precedes CAS checks: the result is evidence of a past commit, never
  # a new permission for external IO. The returned record is the current record.
  def apply(current, key, expected, command, now) do
    with {:ok, {result, _bytes}} <- apply_encoded(current, key, expected, command, now),
         do: {:ok, result}
  end

  # Store writers can persist the bytes produced by the commit validation.
  # A receipt replay or deletion has no document bytes to write.
  def apply_encoded(current, key, expected, command, now),
    do: apply_transition(current, key, expected, command, now, :unchecked)

  # Built-in adapters use the validation of the document just read under their
  # write boundary. A plain record map still goes through the full reader.
  def apply_checked(current, key, expected, command, now),
    do: apply_transition(current, key, expected, command, now, :checked)

  defp apply_transition(current, key, _, %{"operation" => "renew_lease"} = request, now, mode) do
    with true <- Record.timestamp?(now) or {:error, :invalid_time},
         {:ok, request} <- command(request),
         {:ok, checked} <- check_current(current, key, mode),
         current = checked_record(checked),
         {:ok, until_ms} <- Lease.extend(Lease.project(current), request, now),
         next = Lease.put_until(current, until_ms),
         {:ok, bytes} <- Record.encode(next, key, checked) do
      result =
        Map.merge(
          %{record: next, receipt: nil, replayed: false},
          Lease.acknowledgement(until_ms, now)
        )

      {:ok, {result, bytes}}
    end
  end

  defp apply_transition(current, key, expected, command, now, mode) do
    with {:ok, _} <- Record.key(key),
         {:ok, command} <- command(command),
         true <- Record.timestamp?(now),
         {:ok, digest} <- digest(key, expected, command),
         :ok <- seed_authority(current, command),
         {:ok, checked} <- check_current(current, key, mode),
         current = checked_record(checked),
         :ok <- lifetime(current, command) do
      case receipt(current, command, digest) do
        {:ok, receipt} -> {:ok, {%{record: current, receipt: receipt, replayed: true}, nil}}
        {:error, _} = error -> error
        :new -> change(checked, key, expected, command, digest, now)
      end
    else
      false -> {:error, :invalid_time}
      {:error, _} = error -> error
    end
  end

  def command(command) do
    with {:ok, command} <- JSON.normalize(command),
         true <- Record.exact?(command, @command_fields),
         true <- command["operation"] in @operations,
         true <-
           Record.text?(command["operation_id"]) and Record.text?(command["actor_id"]) and
             Record.text?(command["record_id"]),
         true <- is_map(command["payload"]),
         true <- command["operation"] != "renew_lease" or Lease.request?(command["payload"]),
         {:ok, bytes} <- Record.canonical(command),
         true <- byte_size(bytes) <= Record.max_bytes() do
      {:ok, command}
    else
      _ -> {:error, :invalid_command}
    end
  end

  defp expected_data(:absent), do: "absent"
  defp expected_data(value), do: value

  def digest(key, expected, command),
    do:
      Record.digest(%{
        "key" => Record.key_data(key),
        "expected" => expected_data(expected),
        "command" => command
      })

  defp lifetime(nil, _), do: :ok

  defp lifetime(current, command),
    do:
      if(current["record_id"] == command["record_id"], do: :ok, else: {:error, :record_mismatch})

  defp seed_authority({:fork_seed, digest}, %{"payload" => %{"fork_seed" => digest}}), do: :ok
  defp seed_authority(nil, %{"payload" => %{"fork_seed" => _}}), do: {:error, :conflict}
  defp seed_authority(_, _), do: :ok

  defp check_current(nil, _, _), do: {:ok, nil}
  defp check_current({:fork_seed, _}, _, :checked), do: {:ok, nil}
  defp check_current(record, key, :unchecked), do: Record.check(record, key)

  defp check_current(%Record.Checked{record: %{"key" => stored}} = checked, key, :checked) do
    if stored === Record.key_data(key), do: {:ok, checked}, else: {:error, :invalid_record}
  end

  defp check_current(_, _, :checked), do: {:error, :invalid_record}

  defp checked_record(nil), do: nil
  defp checked_record(%Record.Checked{record: record}), do: record

  defp cancellation_history(
         %Record.Checked{
           record: %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 3}}} = e},
           history: history
         },
         %{"operation" => "cancel", "payload" => payload}
       ) do
    if Map.has_key?(payload, "run_id") or Record.model_only_uncertainty?(e),
      do: history
  end

  defp cancellation_history(_, _), do: nil

  defp receipt(nil, _, _), do: :new

  defp receipt(current, command, digest) do
    case current["receipts"][command["operation_id"]] do
      nil -> :new
      %{"digest" => ^digest} = receipt -> {:ok, receipt}
      _ -> {:error, :operation_conflict}
    end
  end

  defp change(nil, key, :absent, %{"operation" => operation, "payload" => p} = c, digest, now)
       when operation in ~w(create create_cancelled) do
    with true <- Record.exact?(Map.delete(p, "fork_seed"), ~w(snapshot execution)),
         {:ok, execution} <-
           initial_execution(p["execution"], now, operation == "create_cancelled"),
         {:ok, _} <- Record.execution_snapshot(p["snapshot"], key, execution),
         true <- operation != "create_cancelled" or aborted_execution?(execution) do
      execution =
        if operation == "create_cancelled",
          do: %{execution | "state" => "cancelled"},
          else: execution

      record = %{
        "record_version" => execution["execution_version"],
        "record_id" => c["record_id"],
        "key" => Record.key_data(key),
        "revision" => 0,
        "snapshot" => p["snapshot"],
        "execution" => execution,
        "receipts" => %{},
        "created_at" => now,
        "updated_at" => now
      }

      commit(record, key, c, digest, now, nil)
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  defp change(nil, _, _, _, _, _), do: {:error, :not_found}

  defp change(%Record.Checked{record: current} = checked, key, expected, c, digest, now) do
    cond do
      current["revision"] !== expected ->
        {:error, :conflict}

      now < current["updated_at"] ->
        {:error, :clock_regressed}

      c["operation"] in ~w(create create_cancelled) ->
        {:error, :conflict}

      c["operation"] not in ~w(delete start) and Record.receipts_full?(current) ->
        {:error, :receipt_limit}

      true ->
        history = cancellation_history(checked, c)

        with {:ok, changed} <- reduce_command(current, c, now, history),
             :ok <- budget_not_regressed(current, changed, c["operation"]),
             :ok <- approvals_not_regressed(current, changed, c["operation"]),
             :ok <- HandoffJournal.preserve(current, changed, c["operation"]),
             :ok <- GuardrailEvidence.preserve(current, changed, c["operation"]),
             :ok <- ExAgent.Continuation.MemoryPolicy.preserve(current, changed, c["operation"]),
             :ok <- snapshot_not_regressed(current, changed) do
          if changed == :delete,
            do: {:ok, {%{record: nil, receipt: nil, replayed: false}, nil}},
            else: commit(changed, key, c, digest, now, checked)
        end
    end
  end

  defp reduce_command(r, %{"operation" => "cancel", "payload" => payload}, _, history)
       when is_list(history),
       do: cancel(r, payload, history)

  defp reduce_command(r, command, now, _history), do: reduce_command(r, command, now)

  defp reduce_command(
         %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => version}}}} = r,
         command,
         now
       )
       when version in [10, 11] do
    case command["operation"] do
      "claim" ->
        reduce(r, "claim", command["payload"], now)

      operation when operation in ~w(recover tool_interrupted) ->
        reduce(r, operation, command["payload"], now)

      "decide" ->
        payload = command["payload"]
        approval = r["execution"]["progress"]["approvals"][payload["approval_id"]]

        if Map.has_key?(payload, "args") and
             not Frame.valid_plan_edit10?(r, approval, payload["args"]),
           do: {:error, :unsupported_operation},
           else: decide(r, command["payload"], command["actor_id"], now)

      operation when operation in ~w(cancel expire) ->
        reduce(r, operation, command["payload"], now)

      "delete" ->
        if r["execution"]["state"] in ~w(completed failed cancelled expired),
          do: reduce(r, "delete", command["payload"], now),
          else: {:error, :active_or_retained}

      "reconcile_model" ->
        reconcile_workflow_model(r, command["payload"], now)

      "reconcile_tool" ->
        reconcile_tool(r, command["payload"], now)

      "retry_effect" ->
        retry_effect(r, command["payload"], command["actor_id"], now, command["operation_id"])

      "acknowledge_history" ->
        acknowledge_history(r, command["payload"], command["actor_id"], now)

      "reconcile" ->
        Capabilities.reject(:manual_reconcile)

      operation
      when operation in ~w(reset_snapshot job_refuse_request job_hold_request adopt) ->
        {:error, :unsupported_operation}

      operation ->
        reduce10(r, operation, command["payload"], now)
    end
  end

  # Composition records have only the published Frame10/11 grammar above.
  defp reduce_command(%{"record_version" => 2}, _, _),
    do: {:error, :unsupported_operation}

  defp reduce_command(r, %{"operation" => "decide"} = command, now),
    do: decide(r, command["payload"], command["actor_id"], now)

  defp reduce_command(r, %{"operation" => "retry_effect"} = command, now),
    do: retry_effect(r, command["payload"], command["actor_id"], now, command["operation_id"])

  defp reduce_command(r, %{"operation" => "supply_input"} = command, now) do
    e = r["execution"]

    with true <- e["state"] == "pending" or {:error, :invalid_transition},
         false <- expired?(e, now),
         {:ok, e} <-
           Retry.authorize_input(
             r,
             command["payload"],
             command["actor_id"],
             now,
             command["operation_id"]
           ) do
      {:ok, put_execution(r, %{e | "state" => if(open?(e), do: "pending", else: "ready")})}
    else
      true -> {:error, :expired}
      {:error, _} = error -> error
    end
  end

  defp reduce_command(r, %{"operation" => "acknowledge_history"} = command, now),
    do: acknowledge_history(r, command["payload"], command["actor_id"], now)

  defp reduce_command(r, %{"operation" => "reconcile_tool", "payload" => payload}, now),
    do: reconcile_tool(r, payload, now)

  defp reduce_command(r, command, now),
    do: reduce(r, command["operation"], command["payload"], now)

  defp initial_execution(e, now, terminal? \\ false)

  defp initial_execution(e, now, terminal?) when is_map(e) do
    structural? = e["kind"] == "composition"

    fields =
      ~w(continuation_id run_id request_id definition policy model_ref deadline_at expires_at progress)

    fields = if structural?, do: (fields -- ~w(request_id model_ref)) ++ ["kind"], else: fields

    execution =
      Map.merge(e, %{
        "execution_version" => if(structural?, do: 2, else: 1),
        "state" => "ready",
        "owner_id" => nil,
        "attempt_id" => nil,
        "fence" => 0,
        "lease_until" => nil,
        "effects" => %{}
      })

    cond do
      not Record.exact?(e, fields) or not Record.execution?(execution) or
        not HandoffJournal.initial?(e["progress"]["runtime"]) or
        (e["progress"]["runtime"]["frame_version"] in [10, 11] and
           (terminal? or not initial_structural_cursor?(e["progress"]["runtime"]) or
              e["progress"]["runtime"]["frontier"] != %{
                "epoch" => 0,
                "state" => "open",
                "reason" => nil,
                "fatal" => nil
              })) or
          Map.has_key?(execution["progress"], "approvals") ->
        {:error, :invalid_execution}

      not terminal? and expired?(execution, now) ->
        {:error, :expired}

      true ->
        {:ok, execution}
    end
  end

  defp initial_execution(_, _, _), do: {:error, :invalid_execution}

  defp initial_structural_cursor?(
         %{"frame_version" => 11, "binding" => %{"kind" => "map"}} = root
       ) do
    # Map creation certifies its execution order and inputs in the first CAS.
    root["cursor"] == "running" and root["flow"]["phase"] == "running" and
      root["children"] == %{} and root["tool_batches"] == %{} and
      root["output_resolutions"] == %{}
  end

  defp initial_structural_cursor?(root), do: root["cursor"] == "empty"

  defp aborted_execution?(execution) do
    case execution["progress"] do
      %{"runtime" => %{"abort_frame_version" => _} = frame} = progress ->
        Record.exact?(progress, ~w(runtime)) and
          ExAgent.Continuation.Frame.valid_abort?(frame) and
          frame["run_id"] === execution["run_id"]

      _ ->
        false
    end
  end

  defp commit(record, key, command, digest, now, previous) do
    revision = record["revision"] + 1

    receipt = %{
      "digest" => digest,
      "revision" => revision,
      "operation" => command["operation"],
      "actor_id" => command["actor_id"],
      "attempt_id" =>
        if(command["operation"] == "claim", do: command["payload"]["attempt_id"], else: nil),
      "continuation_id" => record["execution"]["continuation_id"],
      "run_id" => record["execution"]["run_id"],
      "state" => record["execution"]["state"]
    }

    receipt =
      case command["operation"] do
        "reconcile_tool" ->
          {:ok, target} = Record.digest(command["payload"]["binding"])
          Map.put(receipt, "recovery_target", target)

        "adopt" ->
          Map.put(receipt, "adopted_binding", command["payload"])

        _ ->
          receipt
      end

    record = %{
      record
      | "revision" => revision,
        "updated_at" => now,
        "receipts" => Map.put(record["receipts"], command["operation_id"], receipt)
    }

    if not Record.receipt_capacity?(record) do
      {:error, :receipt_limit}
    else
      with {:ok, bytes} <- encode_commit(record, key, command["operation"], previous) do
        result = %{record: record, receipt: receipt, replayed: false}

        result =
          case command do
            %{"operation" => "claim", "payload" => %{"lease_ms" => _}} ->
              Map.merge(result, Lease.acknowledgement(record["execution"]["lease_until"], now))

            _ ->
              result
          end

        {:ok, {result, bytes}}
      end
    end
  end

  defp encode_commit(record, key, operation, previous) do
    case Record.encode(record, key, previous) do
      {:error, :record_limit} when operation == "batch_begin" ->
        required = byte_size(Jason.encode!(record)) + Record.cleanup_reserve_bytes(record)

        {:error,
         {:workflow_tool_batch_checkpoint_limit, required, Record.checkpoint_limit(record)}}

      result ->
        result
    end
  end

  # A new run keeps the last receipt of each of the 64 most recent runs. Reuse
  # of their run/continuation IDs is rejected; older IDs are random 128-bit
  # values and an older command fails its revision CAS.
  defp reduce(r, "start", %{"snapshot" => snapshot} = p, now) do
    with {:start, _} <-
           ExAgent.Store.FollowUps.consumption(%{"operation" => "start", "payload" => p}),
         {:ok, started} <- reduce(r, "start", Map.delete(p, "snapshot"), now) do
      {:ok, Map.put(started, "snapshot", snapshot)}
    else
      nil -> {:error, :invalid_start}
      {:error, _} = error -> error
    end
  end

  defp reduce(r, "start", p, now) do
    with true <- Record.exact?(p, ~w(execution)),
         true <- r["execution"]["state"] in ~w(completed failed denied expired cancelled),
         :ok <- retained_history(r["execution"]),
         {:ok, execution} <- initial_execution(p["execution"], now),
         :ok <- adopted_start(r, execution),
         false <-
           Enum.any?(r["receipts"], fn {_, receipt} ->
             receipt["continuation_id"] == execution["continuation_id"] or
               receipt["run_id"] == execution["run_id"]
           end) do
      r = Map.put(r, "receipts", Record.compact_receipts(r["receipts"]))
      {:ok, put_execution(r, %{execution | "fence" => r["execution"]["fence"] + 1})}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_start}
    end
  end

  defp reduce(r, "adopt", binding, _now) do
    execution = r["execution"]

    with true <- Record.adoption_binding?(binding),
         true <- execution["state"] in ~w(completed failed denied expired cancelled),
         false <- Record.unresolved?(execution),
         :ok <- retained_history(execution),
         {:ok, messages} <- Message.from_json(r["snapshot"]["message_history"]),
         false <- Frame.open_batch?(messages) do
      {:ok, r}
    else
      {:error, _} = error -> error
      _ -> {:error, :continuation_adoption_blocked}
    end
  end

  # Resumed agents carry the requested run in addition to the lifetime and
  # revision checked by the CAS. Older claim commands keep their original form.
  defp reduce(r, "claim", %{"run_id" => run_id} = p, now) do
    if r["execution"]["run_id"] === run_id do
      reduce(r, "claim", Map.delete(p, "run_id"), now)
    else
      {:error, :continuation_conflict}
    end
  end

  defp reduce(r, "claim", p, now) do
    e = r["execution"]
    lease_field = if Map.has_key?(p, "lease_ms"), do: "lease_ms", else: "lease_until"
    fields = ~w(owner_id attempt_id) ++ [lease_field]

    extended? = Record.exact?(p, fields ++ ~w(deadline_at expires_at active_limit_ms))

    effective =
      if extended? do
        e
        |> Map.put("deadline_at", earlier(e["deadline_at"], p["deadline_at"]))
        |> Map.put("expires_at", earlier(e["expires_at"], p["expires_at"]))
      else
        e
      end

    cond do
      not (Record.exact?(p, fields) or extended?) or
        (extended? and
           (not Record.nullable_timestamp?(p["deadline_at"]) or
              not Record.nullable_timestamp?(p["expires_at"]) or
              not (is_nil(p["active_limit_ms"]) or Record.positive?(p["active_limit_ms"])))) or
        not Record.text?(p["owner_id"]) or not Record.text?(p["attempt_id"]) or
          not claim_window?(lease_field, p[lease_field], now) ->
        {:error, :invalid_command}

      e["state"] != "ready" ->
        {:error, :invalid_transition}

      expired?(effective, now) ->
        {:error, :expired}

      (JobAdmission.retry_at(r) || now) > now ->
        {:error, :invalid_transition}

      reused_attempt?(r, p) ->
        {:error, :attempt_reused}

      true ->
        lease_until = Lease.claim_until(p, effective, now)

        with true <- Record.timestamp?(lease_until) or {:error, :invalid_command},
             {:ok, progress} <- Budget.claim(Budget.tighten(e["progress"], p["active_limit_ms"])) do
          {:ok,
           put_execution(
             r,
             Map.merge(
               Map.delete(effective, "pause_trace"),
               Map.merge(Map.take(p, ~w(owner_id attempt_id)), %{
                 "state" => "claimed",
                 "fence" => e["fence"] + 1,
                 "lease_until" => lease_until,
                 "progress" => progress
               })
             )
           )}
        end
    end
  end

  # A Frame3 claim cannot prove that pre-admission host callbacks were effect-free.
  # Recognize earlier receipts, but never create a fresh release from this command.
  defp reduce(_, "release_claim", _, _), do: {:error, :invalid_transition}

  # The Jobs writer observed refusal at the request gate. A matching epoch
  # can close the effect-free frame at its deadline without extending the
  # lease. A lease lost before the deadline still requires recovery.
  defp reduce(r, "job_refuse_request", p, now) do
    e = r["execution"]

    with :ok <- worker(r, p, ~w(refusal active_budget), now, :finish_at_deadline),
         true <- JobAdmission.initial?(r) and JobAdmission.refusal?(p["refusal"]),
         true <- Budget.valid?(p["active_budget"]) do
      progress =
        e["progress"]
        |> Map.put("active_budget", p["active_budget"])
        |> Budget.confirm_refund(now)

      {state, refusal} = JobAdmission.settle(r, progress, p["refusal"], now)
      e = put_in(e["progress"], Map.put(progress, "job_refusal", refusal))
      {:ok, put_execution(r, release(e, state))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_transition}
    end
  end

  # The refusal is known, but the host must recover the claim before retrying.
  defp reduce(r, "job_hold_request", p, now) do
    with :ok <- worker(r, p, ~w(refusal), now),
         true <- JobAdmission.job?(r) and JobAdmission.hold?(p["refusal"]) do
      {:ok, put_in(r, ~w(execution progress job_refusal), JobAdmission.hold(p["refusal"]))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_transition}
    end
  end

  defp reduce(r, "checkpoint", p, now) do
    with :ok <- worker(r, p, ~w(snapshot progress), now),
         :ok <- no_running(r),
         true <- is_map(p["progress"]) do
      {:ok,
       r |> Map.put("snapshot", p["snapshot"]) |> put_in(["execution", "progress"], p["progress"])}
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  defp reduce(r, "handoff", p, now) do
    fields = ~w(frame snapshot target call_id view)
    fields = if is_map(p["input_guardrail"]), do: ["input_guardrail" | fields], else: fields

    with :ok <- worker(r, p, fields, now),
         :ok <- no_running(r),
         false <- open?(r["execution"]) or expired?(r["execution"], now) do
      HandoffJournal.consume(
        r,
        p["frame"],
        p["snapshot"],
        p["target"],
        p["call_id"],
        p["view"],
        p["input_guardrail"]
      )
    else
      true -> {:error, :invalid_continuation_handoff}
      {:error, _} = error -> error
    end
  end

  # A batch pauses for new approvals, open deferrals or both.
  defp reduce(r, "pause", p, now) do
    deferred? = Deferral.count(r["execution"]) > 0

    with :ok <- worker(r, p, pause_fields(p, ~w(snapshot progress)), now),
         :ok <- no_running(r),
         false <- expired?(r["execution"], now),
         true <- is_map(p["progress"]),
         true <-
           if(Map.has_key?(p["progress"], "approvals"),
             do:
               Approval.collection?(p["progress"]["approvals"]) and
                 valid_pause_approvals?(r, p["progress"]["approvals"], deferred?),
             else: deferred? and not Map.has_key?(r["execution"]["progress"], "approvals")
           ) do
      r =
        r
        |> Map.put("snapshot", p["snapshot"])
        |> put_in(["execution", "progress"], Budget.confirm_refund(p["progress"], now))

      {:ok, pause_execution(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_pause}
    end
  end

  defp reduce(r, "node_checkpoint", p, now) do
    old = r["execution"]["progress"]

    with :ok <- worker(r, p, ~w(node_id snapshot progress), now),
         true <- p["snapshot"] === r["snapshot"],
         true <- Map.delete(old, "runtime") === Map.delete(p["progress"], "runtime"),
         :ok <- Frame.node_transition(old["runtime"], p["progress"]["runtime"], p["node_id"]),
         false <-
           Enum.any?(r["execution"]["effects"], fn {_, effect} ->
             effect["state"] == "running" and
               effect["intent"]["payload"]["run_id"] == p["node_id"]
           end),
         next = put_in(r, ["execution", "progress"], p["progress"]),
         :ok <- Frame.validate_child_binding(next, p["node_id"]) do
      {:ok, next}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_node_checkpoint}
    end
  end

  defp reduce(r, "delegation_outcome", p, now) do
    progress = r["execution"]["progress"]
    old = progress["runtime"]
    child = get_in(old, ["children", p["node_id"]])

    with :ok <- worker(r, p, ~w(node_id snapshot progress), now),
         %{"status" => "completed", "call" => call} <- child,
         true <- p["snapshot"] === r["snapshot"],
         true <- Map.delete(progress, "runtime") === Map.delete(p["progress"], "runtime"),
         current = p["progress"]["runtime"],
         outcome = current["children"][p["node_id"]]["outcome"],
         true <- Record.outcome?(outcome) and Outcome.valid?(outcome["data"]),
         parent = Frame.node(current, child["parent_run_id"]),
         %ExAgent.Message.Part.ToolReturn{} = part <- Frame.outcome(parent, call["call_id"]),
         true <-
           Outcome.final_status?("succeeded", Atom.to_string(part.status), part) and
             part.tool_name == call["tool_name"],
         true <- Outcome.hash(part) == {:ok, outcome["data"]["result_hash"]},
         true <- delegation_phase?(child, outcome, part),
         expected =
           old
           |> Frame.put_node(
             child["parent_run_id"],
             Frame.put_outcome(Frame.node(old, child["parent_run_id"]), part)
           )
           |> put_in(["children", p["node_id"], "outcome"], outcome)
           |> put_in(["children", p["node_id"], "parent_result"], Outcome.encode(part)),
         true <- current === expected do
      {:ok, put_in(r, ["execution", "progress"], p["progress"])}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_delegation_outcome}
    end
  end

  defp reduce(r, "begin_effect", p, now) do
    extended? = Map.has_key?(p, "progress") or Map.has_key?(p, "snapshot")
    fields = if extended?, do: ~w(effect_id intent snapshot progress), else: ~w(effect_id intent)

    with :ok <- worker(r, p, fields, now),
         false <- expired?(r["execution"], now),
         true <- GuardrailEvidence.dispatch_allowed?(r["execution"]),
         true <- Record.text?(p["effect_id"]) and Record.intent?(p["intent"]),
         false <- Map.has_key?(r["execution"]["effects"], p["effect_id"]) do
      effect = %{"intent" => p["intent"], "state" => "running", "outcome" => nil}
      next = put_in(r, ["execution", "effects", p["effect_id"]], effect)

      if extended? do
        with true <-
               (p["intent"]["kind"] == "model" and
                  p["intent"]["payload"]["phase"] == "model_dispatch" and
                  is_map(p["intent"]["payload"]["request_data"])) or
                 (p["intent"]["kind"] == "tool" and
                    is_map(Retry.incoming(r["execution"], p["effect_id"]))),
             :ok <- Frame.validate(p["progress"]["runtime"]),
             next =
               next
               |> Map.put("snapshot", p["snapshot"])
               |> put_in(["execution", "progress"], Map.delete(p["progress"], "job_refusal")),
             :ok <- Frame.graph_evidence(next) do
          {:ok, next}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_model_intent}
        end
      else
        {:ok, next}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_effect}
    end
  end

  defp reduce(r, "outcome", p, now) do
    with :ok <- worker(r, p, ~w(effect_id outcome snapshot progress), now),
         :ok <- effect_running(r, p["effect_id"]),
         true <- Record.outcome?(p["outcome"]) and is_map(p["progress"]) do
      {:ok, save_outcome(r, p)}
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  defp reduce(r, "resolve_call", p, now) do
    with :ok <- worker(r, p, ~w(effect_id intent outcome snapshot progress), now),
         true <- Record.text?(p["effect_id"]) and Record.intent?(p["intent"]),
         true <-
           p["intent"]["kind"] == "tool" and p["intent"]["payload"]["phase"] == "pre_dispatch",
         false <- Map.has_key?(r["execution"]["effects"], p["effect_id"]),
         true <- Record.outcome?(p["outcome"]) and Outcome.valid?(p["outcome"]["data"]),
         true <- p["outcome"]["status"] in ~w(validation_error denied not_executed unknown),
         true <-
           p["outcome"]["data"]["phase"] == "final" and
             p["outcome"]["data"]["raw_hash"] === p["outcome"]["data"]["result_hash"] and
             is_map(p["progress"]),
         true <-
           GuardrailEvidence.reject_call?(p["outcome"], p["intent"], p["progress"]["runtime"]) do
      effect = %{"intent" => p["intent"], "state" => "confirmed", "outcome" => p["outcome"]}
      r = put_in(r, ["execution", "effects", p["effect_id"]], effect)
      {:ok, save_outcome(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_resolution}
    end
  end

  defp reduce(r, "finalize_call", p, now) do
    previous = get_in(r, ["execution", "effects", p["effect_id"], "outcome"])

    with :ok <- worker(r, p, ~w(effect_id outcome snapshot progress), now),
         %{"state" => "confirmed", "intent" => %{"kind" => "tool"} = intent} <-
           r["execution"]["effects"][p["effect_id"]],
         true <-
           Record.outcome?(p["outcome"]) and
             (Outcome.valid?(previous["data"]) or Outcome.supplied?(previous["data"])) and
             Outcome.valid?(p["outcome"]["data"]),
         true <- previous["data"]["phase"] == "raw" and p["outcome"]["data"]["phase"] == "final",
         true <- p["outcome"]["data"]["raw_hash"] === previous["data"]["raw_hash"],
         true <- is_map(p["progress"]),
         runtime = p["progress"]["runtime"],
         frame = Frame.node(runtime, intent["payload"]["run_id"] || runtime["run_id"]),
         part = Frame.outcome_evidence(frame, intent["call_id"]),
         true <- Outcome.final_status?(previous["status"], p["outcome"]["status"], part),
         true <- GuardrailEvidence.finalize?(previous, p["outcome"], part) do
      {:ok, save_outcome(r, p)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_finalization}
    end
  end

  defp reduce(r, "tool_interrupted", p, now) do
    execution = r["execution"]
    effect = execution["effects"][p["effect_id"]]

    with :ok <- worker(r, p, ~w(effect_id), now),
         %{"state" => "running", "intent" => %{"kind" => "tool", "payload" => payload}} <- effect,
         true <- payload["phase"] == "dispatch" and ToolEvidence.effect_class(payload) == :write,
         false <- Retry.retired?(execution, p["effect_id"]) do
      execution = put_in(execution["progress"], Budget.abandon(execution["progress"]))
      {:ok, put_execution(r, release(execution, "uncertain"))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_effect}
    end
  end

  defp reduce(r, "recover", p, now) do
    e = r["execution"]

    cond do
      p != %{} ->
        {:error, :invalid_command}

      e["state"] != "claimed" or e["lease_until"] > now ->
        {:error, :invalid_transition}

      true ->
        # An expired run closes like `expire`: an open external deferral stays
        # unconfirmed. Otherwise an open deferral keeps the run in the inbox.
        e = if expired?(e, now), do: close_deferrals(e), else: e

        state =
          cond do
            unresolved?(e) -> "uncertain"
            expired?(e, now) -> "expired"
            Deferral.count(e) > 0 -> "pending"
            true -> "ready"
          end

        e = put_in(e["progress"], Budget.abandon(e["progress"]))
        {:ok, put_execution(r, release(e, state))}
    end
  end

  # The command binds the normalized proposal and its projected result. The
  # Store derives the frame at commit so the command stays stable on replay.
  defp reduce(r, "reconcile", %{"proposal_hash" => hash} = p, now) do
    e = r["execution"]
    outcome = p["outcome"]

    with true <-
           Record.exact?(p, ~w(effect_id outcome result proposal_hash)) and Outcome.hash?(hash),
         true <- e["state"] == "uncertain" or {:error, :invalid_transition},
         :ok <- effect_unresolved(r, p["effect_id"]),
         %{"intent" => %{"kind" => "tool", "call_id" => call_id, "payload" => intent}} <-
           e["effects"][p["effect_id"]],
         true <- Record.outcome?(outcome) and outcome["status"] not in ~w(unknown deferred),
         {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(p["result"]),
         true <- part.tool_call_id === call_id and part.tool_name === intent["tool_name"],
         true <- Outcome.new(part, GuardrailEvidence.reconciled_phase(e)) == {:ok, outcome},
         runtime = e["progress"]["runtime"],
         run_id = Map.get(intent, "run_id", runtime["run_id"]),
         runtime = Frame.put_outcome(runtime, run_id, part),
         :ok <- Frame.validate(runtime) do
      save_reconciliation(
        r,
        %{
          "effect_id" => p["effect_id"],
          "outcome" => outcome,
          "snapshot" => r["snapshot"],
          "progress" => Map.put(e["progress"], "runtime", runtime)
        },
        now
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_command}
    end
  end

  # Legacy Store commands include the computed frame and snapshot.
  defp reduce(r, "reconcile", p, now) do
    cond do
      not Record.exact?(p, ~w(effect_id outcome snapshot progress)) ->
        {:error, :invalid_command}

      r["execution"]["state"] != "uncertain" ->
        {:error, :invalid_transition}

      not Record.outcome?(p["outcome"]) or p["outcome"]["status"] == "unknown" or
          not is_map(p["progress"]) ->
        {:error, :invalid_command}

      true ->
        with :ok <- effect_unresolved(r, p["effect_id"]) do
          save_reconciliation(r, p, now)
        end
    end
  end

  defp reduce(r, "reconcile_model", p, now) do
    with true <- Record.exact?(p, ~w(effect_id outcome snapshot progress)),
         true <- r["execution"]["state"] in ~w(uncertain ready),
         false <- Retry.retired?(r["execution"], p["effect_id"]),
         %{"intent" => %{"kind" => "model", "payload" => intent}} = effect <-
           r["execution"]["effects"][p["effect_id"]],
         true <-
           effect["state"] == "running" or effect["outcome"]["status"] == "unknown" or
             effect["outcome"]["data"]["state_available"] === false,
         true <-
           Record.outcome?(p["outcome"]) and p["outcome"]["status"] == "succeeded" and
             Outcome.model_valid?(p["outcome"]["data"]) and
             p["outcome"]["data"]["state_available"],
         :ok <- Frame.validate(p["progress"]["runtime"]),
         frame = Frame.node(p["progress"]["runtime"], intent["run_id"]),
         true <-
           frame["cursor"] == "response" and
             frame["model_request_id"] == effect["intent"]["call_id"],
         true <-
           Record.digest(frame["model_data"]) == {:ok, p["outcome"]["data"]["model_state_hash"]} do
      next = save_outcome(r, p)
      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  end

  defp reduce(r, "finish", p, now) do
    with :ok <- worker(r, p, ~w(snapshot progress), now),
         true <- is_map(p["progress"]),
         {:ok, r} <- GuardrailEvidence.settle_stream(r, p["progress"]),
         :ok <- no_running(r),
         {:ok, state} <- GuardrailEvidence.finish_state(r, p["progress"], p["snapshot"]) do
      r =
        r
        |> Map.put("snapshot", p["snapshot"])
        |> put_in(["execution", "progress"], Budget.confirm_refund(p["progress"], now))

      {:ok, put_execution(r, release(r["execution"], state))}
    else
      false -> {:error, :invalid_command}
      {:error, _} = error -> error
    end
  end

  defp reduce(r, "expire", p, now) do
    e = r["execution"]

    cond do
      p != %{} ->
        {:error, :invalid_command}

      not expired?(e, now) or
          (e["state"] not in ~w(ready pending) and
             not (e["execution_version"] == 2 and Record.recovered_model_uncertainty?(e))) ->
        {:error, :invalid_transition}

      true ->
        e = close_deferrals(e)
        {:ok, put_execution(r, release(e, close_state(e, "expired")))}
    end
  end

  # A host-supplied result for a deferral: data only, bound to the deferred
  # outcome by hash. The payload carries only the deferral and its result, so a
  # retry replays whatever else the inbox decided since; the reducer puts the
  # return in the frame. A pending run is ready once nothing else is open; a
  # deferral a cancellation or expiry left unconfirmed resolves its uncertainty
  # and the run keeps that close.
  defp reduce(r, "supply_result", p, now) do
    supply_result(r, p, now, ~w(succeeded failed denied not_executed))
  end

  defp reduce(r, "wake_timer", %{"effect_id" => id, "deferred_hash" => hash} = p, now) do
    with true <- map_size(p) == 2 and Record.text?(id) and Outcome.hash?(hash),
         {:ok, payload, _, _} <-
           Deferral.supplied_payload(r, id, hash, :not_executed, "The deferred timer elapsed.") do
      supply_result(r, payload, now, ~w(not_executed), :timer)
    else
      _ -> {:error, :invalid_command}
    end
  end

  defp reduce(r, "fence_admission", p, _now) do
    if Record.exact?(p, ~w(run_id)) and Record.text?(p["run_id"]) and
         r["execution"]["state"] in ~w(completed failed denied expired cancelled) and
         Record.closed_effects?(r["execution"]) and p["run_id"] != r["execution"]["run_id"] do
      {:ok,
       put_in(r, ["execution", "progress", "admission_fence"], %{
         "version" => 1,
         "run_id" => p["run_id"]
       })}
    else
      {:error, :invalid_transition}
    end
  end

  defp reduce(r, "reset_snapshot", p, _now) do
    if Record.exact?(p, ~w(snapshot)) and
         r["execution"]["state"] in ~w(completed failed denied expired cancelled) and
         Record.closed_effects?(r["execution"]) and is_map(p["snapshot"]) and
         p["snapshot"]["message_history"] == "[]" and
         p["snapshot"]["revision"] === r["snapshot"]["revision"] + 1 do
      {:ok, Map.put(r, "snapshot", p["snapshot"])}
    else
      {:error, :invalid_transition}
    end
  end

  defp reduce(r, "delete", p, _now) do
    if Record.exact?(p, ~w(before)) and Record.timestamp?(p["before"]) and
         r["updated_at"] < p["before"] and
         r["execution"]["state"] in ~w(completed failed denied expired cancelled) and
         Record.closed_effects?(r["execution"]) and
         not Retry.retention_blocked?(r["execution"]),
       do: {:ok, :delete},
       else: {:error, :active_or_retained}
  end

  defp reduce(r, "cancel", p, _now), do: cancel(r, p, nil)
  defp reduce(_, _, _, _), do: {:error, :invalid_transition}

  defp supply_result(r, p, now, statuses, source \\ :host) do
    e = r["execution"]
    effect = e["effects"][p["effect_id"]]

    with true <- Record.exact?(p, ~w(effect_id deferred_hash outcome result)),
         true <- e["state"] in ~w(pending uncertain) or {:error, :invalid_transition},
         true <- not (e["state"] == "pending" and expired?(e, now)) or {:error, :expired},
         true <- Deferral.deferred?(effect) or {:error, :decision_conflict},
         status = if(e["state"] == "pending", do: "deferred", else: "unknown"),
         true <-
           (effect["outcome"]["status"] == status and not Retry.retired?(e, p["effect_id"])) or
             {:error, :decision_conflict},
         true <- Deferral.hash(effect) == {:ok, p["deferred_hash"]},
         :ok <- Deferral.allow_supply(effect, now, source),
         true <-
           Record.outcome?(p["outcome"]) and Outcome.supplied?(p["outcome"]["data"]) and
             not Map.has_key?(p["outcome"]["data"], "supplied_revision") and
             p["outcome"]["data"]["deferred_hash"] === p["deferred_hash"] and
             p["outcome"]["status"] in statuses,
         :ok <- Deferral.allow_supplied_status(effect, p["outcome"]["status"]),
         true <-
           is_binary(p["result"]) and
             Outcome.hash(p["result"]) == {:ok, p["outcome"]["data"]["result_hash"]},
         {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} <-
           ExAgent.Message.from_json(p["result"]),
         intent = effect["intent"],
         true <-
           part.tool_call_id === intent["call_id"] and
             part.tool_name === intent["payload"]["tool_name"] and
             Atom.to_string(part.status) == p["outcome"]["status"],
         runtime = e["progress"]["runtime"],
         run_id = intent["payload"]["run_id"],
         call_id = part.tool_call_id,
         %{"outcomes" => outcomes} = node when not is_map_key(outcomes, call_id) <-
           Frame.node(runtime, run_id),
         runtime =
           Frame.put_node(runtime, run_id, put_in(node, ["outcomes", call_id], p["result"])),
         :ok <- Frame.validate(runtime) do
      outcome =
        if is_integer(Deferral.wake_at(effect)) or GuardrailEvidence.reconciled_phase(e) == "raw",
          do: put_in(p["outcome"], ~w(data supplied_revision), r["revision"] + 1),
          else: p["outcome"]

      r =
        save_outcome(r, %{
          "effect_id" => p["effect_id"],
          "outcome" => outcome,
          "snapshot" => r["snapshot"],
          "progress" => Map.put(e["progress"], "runtime", runtime)
        })

      state =
        cond do
          e["state"] == "uncertain" -> settled(r, now)
          open?(r["execution"]) -> "pending"
          true -> "ready"
        end

      {:ok, put_in(r, ["execution", "state"], state)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_command}
    end
  end

  defp reconcile_tool(r, %{"deferred_hash" => hash} = p, now) do
    with true <- Record.exact?(p, ~w(binding result deferred_hash)) and Outcome.hash?(hash),
         {:ok, _intent, part} <- ToolRecovery.checked_part(r, p["binding"], p["result"], hash),
         {:ok, outcome} <- Outcome.supplied(part, hash) do
      supplied = %{
        "effect_id" => p["binding"]["effect_id"],
        "deferred_hash" => hash,
        "outcome" => outcome,
        "result" => p["result"]
      }

      supply_result(r, supplied, now, ~w(succeeded tool_error failed denied not_executed))
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  end

  defp reconcile_tool(r, p, now) do
    with true <- Record.exact?(p, ~w(binding result)),
         id = p["binding"]["effect_id"],
         {:ok, intent, part} <- ToolRecovery.checked_part(r, p["binding"], p["result"], nil) do
      target = %{
        "run_id" => intent["payload"]["run_id"],
        "request_id" => intent["payload"]["model_request_id"],
        "call_id" => intent["call_id"]
      }

      if root10(r)["frame_version"] in [10, 11] do
        payload =
          Map.merge(target, %{
            "result" => p["result"],
            "control" => %{"retry" => false, "error" => nil}
          })

        payload =
          if part.status == :not_executed,
            do: payload,
            else:
              Map.put(
                payload,
                "usage",
                ExAgent.Message.Usage.to_map(ExAgent.Message.Usage.qualify(nil))
              )

        with {:ok, next} <- mutate10(r, "outcome", payload, now) do
          {:ok, put_in(next, ["execution", "state"], settled(next, now))}
        end
      else
        with {:ok, r} <- reconcile_tool_usage3(r, target, id, part.status) do
          phase = GuardrailEvidence.reconciled_phase(r["execution"])
          {:ok, outcome} = Outcome.new(part, phase)
          {:ok, hash} = Outcome.hash(p["result"])

          reduce(
            r,
            "reconcile",
            %{
              "effect_id" => id,
              "outcome" => outcome,
              "result" => p["result"],
              "proposal_hash" => hash
            },
            now
          )
        end
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_reconciliation}
  end

  defp reconcile_tool_usage3(r, _, _, :not_executed), do: {:ok, r}

  defp reconcile_tool_usage3(r, target, id, _) do
    root = root10(r)
    run = target["run_id"]
    operation = tool_contribution10(root, target, id, ExAgent.Message.Usage.qualify(nil))

    if Enum.any?(
         root["scope"]["operations"],
         &(&1["run_id"] == run and &1["id"] == operation["id"])
       ) do
      {:ok, r}
    else
      scope = update_in(root["scope"], ["operations"], &(&1 ++ [operation]))
      root = Frame.with_scope(root, scope)
      progress = r["execution"]["progress"]

      with {:ok, snapshot, runtime} <- ModelRecovery.refresh_usage(r["snapshot"], root, progress) do
        {:ok,
         r
         |> Map.put("snapshot", snapshot)
         |> put_in(["execution", "progress", "runtime"], runtime)}
      end
    end
  end

  defp cancel(r, p, history) do
    if cancellable?(r, r["execution"], p) do
      r = discard_provisional_turn(r, history)
      e = close_deferrals(r["execution"])
      e = put_in(e["progress"], Budget.abandon(e["progress"]))
      {:ok, put_execution(r, release(e, close_state(e, "cancelled")))}
    else
      {:error, :invalid_transition}
    end
  end

  defp cancellable?(_, %{"state" => state} = e, p) when p == %{},
    do: state in ~w(ready claimed pending) or Record.recovered_model_uncertainty?(e)

  defp cancellable?(_, %{"state" => state, "run_id" => run} = e, %{"run_id" => run} = p)
       when map_size(p) == 1,
       do: state in ~w(ready pending) or Record.recovered_model_uncertainty?(e)

  defp cancellable?(
         r,
         %{"run_id" => run} = e,
         %{"run_id" => run, "attempt_id" => attempt} = p
       )
       when map_size(p) == 2 and is_binary(attempt),
       do: owned_resume?(r, e, attempt)

  defp cancellable?(_, _, _), do: false

  defp owned_resume?(_, %{"state" => "claimed", "attempt_id" => attempt}, attempt), do: true

  # The resumed writer may already have released its claim before the Server
  # reads the task's reply. Only its latest pause or uncertain outcome qualifies.
  defp owned_resume?(r, %{"state" => state, "run_id" => run}, attempt)
       when state in ~w(pending uncertain) do
    revision = r["revision"]
    receipts = Map.values(r["receipts"])
    latest = Enum.find(receipts, &(&1["revision"] == revision))

    {state, latest["operation"]} in [{"pending", "pause"}, {"uncertain", "outcome"}] and
      match?(
        %{"attempt_id" => ^attempt},
        receipts
        |> Enum.filter(&(&1["run_id"] == run and &1["operation"] == "claim"))
        |> Enum.max_by(& &1["revision"], fn -> nil end)
      )
  end

  defp owned_resume?(_, _, _), do: false

  # Keep accepted history when closing a Server turn or a lost model request.
  # The frame and effect receipts remain the evidence for the unfinished turn.
  defp discard_provisional_turn(
         %{
           "snapshot" => %{"message_history" => encoded} = snapshot,
           "execution" => %{
             "progress" => %{
               "runtime" => %{"frame_version" => 3, "first_new_message_index" => index}
             }
           }
         } = record,
         messages
       )
       when is_list(messages) and is_binary(encoded) and is_integer(index) and index >= 0 do
    case Enum.split(messages, index) do
      {_, []} ->
        record

      {accepted, _} ->
        snapshot =
          snapshot
          |> Map.put("message_history", Message.to_json(accepted))
          |> Map.update("revision", 1, &(&1 + 1))

        snapshot =
          case snapshot["accepted_rows"] do
            [_ | _] = rows ->
              Map.put(
                snapshot,
                "accepted_rows",
                Enum.take_while(rows, fn [pos, _] -> pos < index end)
              )

            _ ->
              snapshot
          end

        %{record | "snapshot" => snapshot}
    end
  end

  defp discard_provisional_turn(record, _), do: record

  # An open external deferral may still take effect: closing its run leaves the
  # effect unconfirmed. Input and timer deferrals only wait for a datum or a time.
  defp close_deferrals(e) do
    open = Map.new(Deferral.open(e))

    effects =
      Map.new(e["effects"], fn {id, effect} ->
        if Map.has_key?(open, id) and effect["outcome"]["data"]["kind"] == "external",
          do: {id, put_in(effect, ["outcome", "status"], "unknown")},
          else: {id, effect}
      end)

    %{e | "effects" => effects}
  end

  # Narrow data-only operations. Callback results are trusted command inputs;
  # every mutation is assembled here and certified before Store saves anything.
  defp reduce10(r, operation, p, now) do
    root = r["execution"]["progress"]["runtime"]
    version = root["frame_version"]

    fields =
      case operation do
        op when op in ~w(flow_select_begin flow_merge_begin) and version == 11 ->
          []

        "flow_select" when version == 11 ->
          ~w(selected)

        "flow_merge" when version == 11 ->
          ~w(result elapsed_ms)

        "flow_branch_done" when version == 11 ->
          ~w(branch_id)

        "flow_host_failed" when version == 11 ->
          ~w(error marker elapsed_ms)

        "step_input" ->
          ~w(node_id node authority)

        "node_attach" ->
          ~w(run_id request_id call_id node_id node authority)

        "begin_effect" ->
          if(Map.has_key?(p, "call_id"),
            do: ~w(run_id request_id call_id),
            else: ~w(run_id request_id request_data)
          )

        "outcome" ->
          if(Map.has_key?(p, "call_id"),
            do:
              ~w(run_id request_id call_id result control) ++
                if(Map.has_key?(p, "usage"), do: ["usage"], else: []) ++
                if(Map.has_key?(p, "observation"), do: ["observation"], else: []),
            else: ~w(run_id request_id response model_data)
          )

        "batch_begin" ->
          ~w(run_id request_id)

        "call_prepared" ->
          ~w(run_id request_id call_id args)

        "call_reject" ->
          ~w(run_id request_id call_id reason error)

        "call_settle" ->
          ~w(run_id request_id call_id result control)

        op when op in ~w(call_prepare call_wait call_wrap) ->
          ~w(run_id request_id call_id)

        op when op in ~w(tool_resolution batch_consume) ->
          ~w(run_id request_id)

        "output_resolution" ->
          ~w(run_id request_id resolution)

        op when op in ~w(output_consume commentary_consume) ->
          ~w(run_id request_id)

        "node_fail" ->
          optional = if version == 10, do: ~w(admission elapsed_ms), else: ~w(admission)
          ~w(node_id) ++ Enum.filter(optional, &Map.has_key?(p, &1))

        op when op in ~w(node_suspend node_complete) ->
          ~w(node_id)

        "step_output" ->
          ~w(node_id elapsed_ms)

        "pause" ->
          pause_fields(p, ~w(elapsed_ms))

        "finish" ->
          ~w(elapsed_ms)

        "frontier_open" ->
          []

        _ ->
          nil
      end

    with {:fields, true} <- {:fields, is_list(fields)},
         :ok <- worker(r, p, ["epoch" | fields], now),
         false <- expired?(r["execution"], now),
         true <- p["epoch"] === root["frontier"]["epoch"],
         true <-
           version != 11 or
             operation not in ~w(begin_effect call_prepare call_prepared node_attach batch_begin) or
             not Map.has_key?(root["flow"]["failures"], Frame.branch_id11(root, p["run_id"])),
         true <-
           is_nil(root["frontier"]["fatal"]) or
             operation in ~w(outcome call_settle output_resolution finish flow_branch_done),
         true <- operation == "frontier_open" or root["frontier"]["state"] != "quiescent",
         {:ok, next} <- mutate10(r, operation, p, now) do
      next = if version == 11, do: close_call_fatal11(next), else: close_call_fatal10(next)

      # A sequence has a single step owner. Its drain and failure can commit in
      # this same CAS so that retrying a lost ACK yields the terminal record.
      if operation == "node_fail" and Map.has_key?(p, "elapsed_ms"),
        do: mutate10(next, "finish", p, now),
        else: {:ok, next}
    else
      {:fields, false} -> {:error, :unsupported_operation}
      {:error, _} = error -> error
      _ -> {:error, :invalid_frame10_transition}
    end
  rescue
    _ -> {:error, :invalid_frame10_transition}
  end

  defp close_call_fatal11(record) do
    root = root10(record)
    failures = ExAgent.Continuation.ToolEvidence.branch_fatals11(record)
    record = put_root10(record, put_in(root, ["flow", "failures"], failures))

    if root["binding"]["failure_policy"] == "fail_fast",
      do: close_call_fatal10(record),
      else: record
  end

  defp close_call_fatal10(record) do
    root = root10(record)

    case {root["cursor"], ExAgent.Continuation.ToolEvidence.selected_call_fatal10(record)} do
      {_, nil} ->
        record

      {cursor, fatal} when cursor != "failed" ->
        frontier = %{
          "epoch" =>
            root["frontier"]["epoch"] + if(root["frontier"]["state"] == "open", do: 1, else: 0),
          "state" => "draining",
          "reason" => "fatal",
          "fatal" => fatal
        }

        put_root10(record, Map.put(root, "frontier", frontier))

      _ ->
        record
    end
  end

  defp mutate10(r, "finish", p, now) do
    root = root10(r)
    true = Record.counter?(p["elapsed_ms"]) and Frame.call_fatal_closable10?(r)
    error = root["frontier"]["fatal"]["error"]

    children =
      Map.new(root["children"], fn {id, node} ->
        {id,
         if(node["status"] in ~w(completed failed),
           do: node,
           else: node |> Map.put("status", "cancelled") |> Map.put("error", error)
         )}
      end)

    batches =
      Map.new(root["tool_batches"], fn {id, batch} ->
        calls =
          Map.new(batch["calls"], fn {call_id, call} ->
            {call_id,
             if(call["state"] == "settled",
               do: call,
               else: call |> Map.put("state", "blocked") |> Map.put("blocked_by", "fatal")
             )}
          end)

        {id, Map.put(batch, "calls", calls)}
      end)

    root =
      root
      |> Map.put("children", children)
      |> Map.put("tool_batches", batches)
      |> Map.put("cursor", "failed")
      |> put_in(["frontier", "state"], "quiescent")

    root =
      if root["frame_version"] == 11, do: put_in(root, ["flow", "phase"], "failed"), else: root

    r = put_root10(r, root)

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "failed"))}
  end

  defp mutate10(r, operation, p, _now) when operation in ~w(step_input node_attach) do
    root = root10(r)
    node = p["node"]
    id = p["node_id"]
    true = Record.text?(id) and not Map.has_key?(root["children"], id)

    true =
      node["status"] == "running" and node["frame"]["run_step"] == 0 and
        node["frame"]["cursor"] == "request" and is_nil(node["frame"]["model_request_id"])

    true = node["frame"]["outcomes"] == %{}

    root =
      if operation == "step_input" do
        true =
          root["frontier"]["state"] == "open" and
            if(root["frame_version"] == 11,
              do:
                root["flow"]["phase"] == "running" and root["cursor"] == "running" and
                  node["link"]["step_id"] in root["flow"]["selected"],
              else: root["cursor"] in ~w(empty between_steps)
            )

        true = node["link"]["kind"] == "step" and node["parent_run_id"] == root["run_id"]
        Map.put(root, "cursor", "running")
      else
        call = call10(root, p)
        true = call["state"] == "prepared" and is_nil(call["source"])
        :ok = resources10(root, p["run_id"], :reserved)

        true =
          node["parent_run_id"] == p["run_id"] and
            node["link"] ===
              Map.merge(call["binding"], %{
                "kind" => "delegate",
                "parent_request_id" => p["request_id"],
                "call_id" => p["call_id"]
              })

        put_call10(root, p, %{
          call
          | "state" => "child",
            "source" => %{"kind" => "child", "id" => id}
        })
      end

    scope =
      put_in(root["scope"], ["nodes", id], %{
        "parent_run_id" => node["parent_run_id"],
        "requests" => 0,
        "tools" => 0
      })

    root = root |> put_in(["children", id], node) |> put_in(["authority", id], p["authority"])
    {:ok, put_root10(r, Frame.with_scope(root, scope))}
  end

  defp mutate10(r, "begin_effect", %{"call_id" => _} = p, _now) do
    root = root10(r)
    call = call10(root, p)
    true = call["state"] == "prepared" and root["frontier"]["state"] in ~w(open draining)

    descriptor =
      Frame.request_data10(r, p["run_id"], p["request_id"])["tool_descriptors"][
        call["binding"]["tool_name"]
      ]

    false = Map.has_key?(descriptor, "delegation")
    canonical = ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])
    id = Retry.active_id(r["execution"], canonical)
    false = Map.has_key?(r["execution"]["effects"], id)
    retry = Retry.incoming(r["execution"], id)
    :ok = resources10(root, p["run_id"], if(retry, do: {:batch, 1}, else: :reserved))

    payload =
      r
      |> Frame.dispatch_binding10(p["run_id"], p["request_id"], p["call_id"], call["binding"])
      |> Map.merge(
        ToolEvidence.dispatch_controls(descriptor, p["run_id"], p["request_id"], p["call_id"])
      )
      |> Map.merge(%{
        "run_id" => p["run_id"],
        "model_request_id" => p["request_id"],
        "phase" => "dispatch"
      })

    {root, payload} = retry_dispatch10(root, payload, p, id, retry)
    intent = %{"kind" => "tool", "call_id" => p["call_id"], "payload" => payload}

    root =
      put_call10(root, p, %{
        call
        | "state" => "dispatching",
          "source" => %{"kind" => "effect", "id" => id}
      })

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", id], %{
       "intent" => intent,
       "state" => "running",
       "outcome" => nil
     })}
  end

  defp mutate10(r, "begin_effect", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]

    true =
      (root["frontier"]["state"] == "open" or
         (root["frame_version"] == 11 and root["frontier"]["reason"] == "approval")) and
        node["status"] == "running"

    true =
      root["frame_version"] != 11 or
        not Map.has_key?(root["flow"]["failures"], Frame.branch_id11(root, p["run_id"]))

    true = node["frame"]["cursor"] == "request" and node["frame"]["outcomes"] == %{}
    true = ExAgent.Continuation.RequestData.valid10?(p["request_data"])
    :ok = resources10(root, p["run_id"], :request)

    true =
      Record.digest(node["frame"]["model_data"]) == {:ok, p["request_data"]["model_state_hash"]}

    true =
      Enum.all?(r["execution"]["effects"], fn {_, e} ->
        e["intent"]["call_id"] != p["request_id"]
      end)

    step = node["frame"]["run_step"] + 1
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    true = ExAgent.Retention.executable?(messages)

    payload = %{
      "run_id" => p["run_id"],
      "phase" => "model_dispatch",
      "step" => step,
      "history_index" => length(messages),
      "request_data" => p["request_data"]
    }

    payload =
      case Retry.model_plan(r["execution"], node["frame"]) do
        nil ->
          payload

        %{"plan" => plan, "data" => data} ->
          true = p["request_id"] === plan["new_request_id"] and p["request_data"] === data

          Map.merge(payload, %{
            "retry_of" => plan["original_effect_id"],
            "idempotency_key" => plan["idempotency_key"]
          })
      end

    intent = %{
      "kind" => "model",
      "call_id" => p["request_id"],
      "payload" => payload
    }

    id =
      "model-" <> elem(Record.digest([p["run_id"], p["request_id"], "model", p["request_id"]]), 1)

    ancestors = ancestors10(root["scope"], p["run_id"])

    op = %{
      "id" => ["model", p["request_id"]],
      "run_id" => p["run_id"],
      "usage" => nil,
      "terminal_usage" => nil,
      "complete" => false,
      "ancestors" => Map.new(ancestors, &{&1, nil})
    }

    scope =
      root["scope"]
      |> update_in(["operations"], &(&1 ++ [op]))
      |> count10(ancestors, "requests", 1)

    node =
      node
      |> put_in(["frame", "run_step"], step)
      |> put_in(["snapshot", "revision"], step)
      |> put_in(["frame", "model_request_id"], p["request_id"])
      # The attached input precedes request preparation. Bind the effective
      # request in the same CAS as its intent, not a pre-preparation inventory or
      # an attempt-local timeout. The certificate also checks every prior request,
      # so this cannot silently replace a previously confirmed binding.
      |> put_in(["frame", "selected_tools"], p["request_data"]["tools"])
      |> put_in(["frame", "settings"], p["request_data"]["settings"])
      |> put_in(["frame", "output_fingerprint"], p["request_data"]["output_fingerprint"])

    root = root |> put_in(["children", p["run_id"]], node) |> Frame.with_scope(scope)

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", id], %{
       "intent" => intent,
       "state" => "running",
       "outcome" => nil
     })}
  end

  defp mutate10(r, "outcome", %{"call_id" => _} = p, _now) do
    root = root10(r)
    call = call10(root, p)
    true = call["state"] == "dispatching" and is_nil(call["raw"])
    part = part10(p["result"])
    true = is_nil(part.usage)
    {:ok, outcome} = Outcome.new(part, "raw")
    call = %{call | "raw" => %{"result" => p["result"], "control" => p["control"]}}
    root = root |> put_call10(p, call) |> observe10(p, p["result"])

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", call["source"]["id"], "outcome"], outcome)
     |> put_in(["execution", "effects", call["source"]["id"], "state"], "confirmed")}
  end

  defp mutate10(r, "outcome", p, _now) do
    {id, _effect} =
      Enum.find(r["execution"]["effects"], fn {_, e} ->
        e["intent"]["kind"] == "model" and e["intent"]["call_id"] == p["request_id"] and
          e["intent"]["payload"]["run_id"] == p["run_id"]
      end)

    {:ok, [%ExAgent.Message.Response{} = response]} = ExAgent.Message.from_json(p["response"])
    {:ok, confirm_workflow_model(r, id, response, p["model_data"])}
  end

  defp mutate10(r, "batch_begin", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]

    true =
      (root["frontier"]["state"] == "open" or
         (root["frame_version"] == 11 and root["frontier"]["state"] == "draining" and
            root["frontier"]["reason"] == "approval")) and node["status"] == "running" and
        node["frame"]["cursor"] == "response"

    true = node["frame"]["model_request_id"] == p["request_id"]
    key = batch_key10(p)
    false = Map.has_key?(root["tool_batches"], key)
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    calls = ExAgent.Message.Response.tool_calls(List.last(messages))
    :ok = resources10(root, p["run_id"], {:batch, length(calls)})
    data = Frame.request_data10(r, p["run_id"], p["request_id"])

    limits =
      Map.new(calls, fn call ->
        {call.tool_name,
         %{
           "schema_hash" => data["tools"][call.tool_name],
           "max_retries" =>
             get_in(data, ["tool_descriptors", call.tool_name, "max_retries"]) ||
               ExAgent.Continuation.ToolEvidence.unknown_tool_retries()
         }}
      end)

    batch = %{
      "run_id" => p["run_id"],
      "request_id" => p["request_id"],
      "limits" => limits,
      "calls" =>
        Map.new(
          calls,
          &{&1.tool_call_id,
           %{
             "state" => "queued",
             "binding" => nil,
             "source" => nil,
             "raw" => nil,
             "result" => nil,
             "control" => nil,
             "blocked_by" => nil
           }}
        ),
      "observations" => %{},
      "resolution" => nil,
      "consumption" => nil
    }

    scope =
      root["scope"]
      |> update_in(
        ["batches"],
        &(&1 ++ [%{"id" => p["request_id"], "run_id" => p["run_id"], "count" => length(calls)}])
      )
      |> count10(ancestors10(root["scope"], p["run_id"]), "tools", length(calls))

    root =
      root
      |> put_in(["tool_batches", key], batch)
      |> put_in(["children", p["run_id"], "frame", "cursor"], "batch")
      |> Frame.with_scope(scope)

    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, operation, p, _now)
       when operation in ~w(call_prepare call_prepared call_wait call_wrap call_settle) do
    root = root10(r)
    call = call10(root, p)
    true = root["children"][p["run_id"]]["status"] == "running"

    {call, root, r} =
      case operation do
        "call_prepare" ->
          true = call["state"] == "queued"
          {%{call | "state" => "preparing"}, root, r}

        "call_prepared" ->
          true =
            call["state"] == "preparing" or
              (call["state"] == "approval" and
                 (root["frontier"]["state"] == "open" or
                    (root["frame_version"] == 11 and
                       root["frontier"]["state"] == "draining" and
                       root["frontier"]["reason"] == "approval" and
                       is_nil(root["frontier"]["fatal"]))) and
                 Frame.authorized10?(
                   r,
                   p["run_id"],
                   p["request_id"],
                   p["call_id"],
                   call["binding"]
                 ))

          batch = root["tool_batches"][batch_key10(p)]

          original =
            Enum.find(
              ExAgent.Continuation.ToolEvidence.calls(r, batch),
              &(&1.tool_call_id == p["call_id"])
            )

          binding = %{
            "tool_name" => original.tool_name,
            "args" => p["args"],
            "schema_hash" => batch["limits"][original.tool_name]["schema_hash"],
            "call_hash" => elem(Outcome.call_hash(original), 1)
          }

          true = call["state"] != "approval" or binding === call["binding"]

          {%{call | "state" => "prepared", "binding" => binding}, root, r}

        "call_wait" ->
          true = call["state"] == "prepared"

          {:ask, _} = Frame.permission10(r, p["run_id"], p["request_id"], call["binding"])

          frontier =
            if root["frontier"]["state"] == "open",
              do: %{
                "epoch" => root["frontier"]["epoch"] + 1,
                "state" => "draining",
                "reason" => "approval",
                "fatal" => nil
              },
              else: root["frontier"]

          {%{call | "state" => "approval"}, Map.put(root, "frontier", frontier), r}

        "call_wrap" ->
          true = call["state"] in ~w(dispatching child) and not is_nil(call["raw"])
          {%{call | "state" => "wrapping"}, root, r}

        "call_settle" ->
          true = call["state"] == "wrapping" and not is_nil(call["raw"])
          part = part10(p["result"])
          true = is_nil(part.usage) and part.status != :unknown
          {:ok, raw_hash} = Outcome.hash(call["raw"]["result"])
          {:ok, outcome} = Outcome.new(part, "final", raw_hash)
          true = call["source"]["kind"] in ~w(effect child)

          r =
            if call["source"]["kind"] == "effect",
              do: put_in(r, ["execution", "effects", call["source"]["id"], "outcome"], outcome),
              else: r

          root =
            put_in(
              root,
              ["children", p["run_id"], "frame", "outcomes", p["call_id"]],
              p["result"]
            )

          {%{call | "state" => "settled", "result" => p["result"], "control" => p["control"]},
           root, r}
      end

    {:ok, put_root10(r, put_call10(root, p, call))}
  end

  defp mutate10(r, "call_reject", p, _now) do
    root = root10(r)
    call = call10(root, p)
    batch = root["tool_batches"][batch_key10(p)]

    original =
      Enum.find(
        ExAgent.Continuation.ToolEvidence.calls(r, batch),
        &(&1.tool_call_id == p["call_id"])
      )

    prepared = p["reason"] in ~w(permission_denied admission_error reviewer_denied)
    denial = reviewer_denial10(r, p, call)

    allowed? =
      p["reason"] == "permission_denied" and
        match?({:allow, _}, Frame.permission10(r, p["run_id"], p["request_id"], call["binding"]))

    true =
      (call["state"] == if(prepared, do: "prepared", else: "preparing") and
         p["reason"] != "reviewer_denied") or
        (call["state"] == "approval" and p["reason"] == "permission_denied" and
           not allowed?) or
        (call["state"] == "approval" and p["reason"] == "reviewer_denied" and
           is_nil(p["error"]) and not is_nil(denial))

    data = Frame.request_data10(r, p["run_id"], p["request_id"])
    true = p["reason"] != "unknown_tool" or is_nil(data["tool_descriptors"][original.tool_name])

    false = allowed?

    {:ok, raw} =
      if p["reason"] == "reviewer_denied",
        do: {:ok, ExAgent.Continuation.ToolEvidence.reviewer_raw10(original, denial)},
        else: ExAgent.Continuation.ToolEvidence.host_raw10(p["reason"], original, p["error"])

    source =
      if prepared,
        do: %{"kind" => "host", "reason" => p["reason"]},
        else: %{
          "kind" => "host",
          "phase" => "unprepared",
          "reason" => p["reason"],
          "tool_name" => original.tool_name,
          "call_hash" => elem(Outcome.call_hash(original), 1)
        }

    call = %{
      call
      | "state" => "settled",
        "source" => source,
        "raw" => raw,
        "result" => raw["result"],
        "control" => raw["control"]
    }

    id = ExAgent.Continuation.ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])

    root =
      root
      |> put_call10(p, call)
      |> put_in(
        ["tool_batches", batch_key10(p), "observations", id],
        ExAgent.Continuation.ToolEvidence.pre_dispatch()
      )
      |> put_in(["children", p["run_id"], "frame", "outcomes", p["call_id"]], raw["result"])

    {:ok, put_root10(r, root)}
  end

  # Trusted producer attestations: validation/hook callbacks are not rerun by
  # transitions or Record.decode. Identity, phase, history and limits are checked
  # here and by the global certificate before the CAS can commit.
  defp mutate10(r, "output_resolution", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    request = p["request_id"]
    entry = p["resolution"]

    true = node["status"] == "running" and node["frame"]["cursor"] == "response"
    true = node["frame"]["model_request_id"] === request
    true = entry["run_id"] === p["run_id"] and entry["request_id"] === request
    true = is_nil(root["output_resolutions"][request])
    true = is_nil(root["tool_batches"][batch_key10(p)])
    {:ok, _} = ExAgent.Continuation.OutputResolution.output_config(entry)
    true = is_nil(entry["result_omitted"]) or node["link"]["kind"] == "step"

    veto = entry["decision"] == "veto" and root["frame_version"] == 11
    true = entry["decision"] in ~w(succeeded retry) or veto
    used = node["frame"]["output_retries_used"]
    limit = node["frame"]["limits"]["output_retries"]
    true = used <= limit
    exhausted = entry["decision"] == "retry" and used == limit
    true = is_nil(root["frontier"]["fatal"]) or exhausted or veto
    root = put_in(root, ["output_resolutions", request], entry)

    if exhausted do
      {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
      {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])

      node =
        node
        |> Map.put("status", "failed")
        |> Map.put("error", ExAgent.Continuation.OutputResolution.exhaustion_error10())
        |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))

      if node["link"]["kind"] == "delegate" do
        complete_delegate10(r, root, node, %{"node_id" => p["run_id"]})
      else
        {:ok, put_root10(r, put_in(root, ["children", p["run_id"]], node))}
      end
    else
      {:ok, put_root10(r, root)}
    end
  end

  defp mutate10(r, "output_consume", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    entry = root["output_resolutions"][p["request_id"]]
    true = node["status"] == "running" and node["frame"]["cursor"] == "response"
    true = node["frame"]["model_request_id"] === p["request_id"]
    true = entry["decision"] == "retry" and entry["run_id"] === p["run_id"]
    true = node["frame"]["output_retries_used"] < node["frame"]["limits"]["output_retries"]
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))
      |> put_in(["frame", "cursor"], "request")
      |> update_in(["frame", "output_retries_used"], &(&1 + 1))

    {:ok, put_root10(r, put_in(root, ["children", p["run_id"]], node))}
  end

  defp mutate10(r, "commentary_consume", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]
    frame = node["frame"]
    true = node["status"] == "running" and frame["cursor"] == "response"
    true = frame["model_request_id"] === p["request_id"]
    {:ok, messages} = Message.from_json(node["snapshot"]["message_history"])
    true = Frame.commentary_response10?(root, p["run_id"], p["request_id"], List.last(messages))

    root = put_in(root, ["children", p["run_id"], "frame", "cursor"], "request")
    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, operation, p, now) when operation in ~w(node_complete step_output) do
    root = root10(r)
    node = root["children"][p["node_id"]]

    true =
      node["status"] == "running" and
        node["link"]["kind"] == if(operation == "step_output", do: "step", else: "delegate") and
        node["frame"]["cursor"] == "response"

    if operation == "step_output" do
      true =
        Record.counter?(p["elapsed_ms"]) and
          (root["frontier"]["state"] == "open" or
             (root["frame_version"] == 11 and root["frontier"]["reason"] == "approval"))

      true = root["frame_version"] == 11 or Frame.active_step_id(root) == p["node_id"]
    end

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["parent_run_id"] != p["node_id"] or n["status"] == "completed"
      end)

    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    response = List.last(messages)

    entry = root["output_resolutions"][node["frame"]["model_request_id"]]

    {result, omitted, messages} =
      if is_nil(entry) do
        true = Message.Response.text_result?(response)

        {:ok, fingerprint} =
          Frame.output_fingerprint(%{
            output_mode: :text,
            allow_text_output: true,
            output_object: nil,
            output_tools: []
          })

        true = node["frame"]["output_fingerprint"] === fingerprint
        {ExAgent.Message.Response.text(response), nil, messages}
      else
        true = entry["decision"] == "succeeded"
        # A sequence may ACK a completed, unrepresentable typed value and report
        # its checkpoint omission. Delegated completion must still have raw data.
        true = operation == "step_output" or is_nil(entry["result_omitted"])
        {:ok, [message]} = ExAgent.Message.from_json(entry["parts"])
        {entry["result"], entry["result_omitted"], messages ++ [message]}
      end

    node =
      node
      |> Map.put("status", "completed")
      |> Map.put("result", result)
      |> Map.put("result_omitted", omitted)
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages))
      |> put_in(["frame", "cursor"], "finish")

    node =
      case ExAgent.Continuation.ToolEvidence.child_retention_error10(root, node, result) do
        nil ->
          node

        error ->
          node
          |> Map.put("status", "failed")
          |> Map.put("result", nil)
          |> Map.put("result_omitted", nil)
          |> Map.put("error", error)
          |> put_in(["frame", "cursor"], "response")
      end

    if operation == "step_output" do
      terminal? =
        root["frame_version"] == 10 and
          node["link"]["index"] == length(root["binding"]["steps"]) - 1

      root =
        root
        |> put_in(["children", p["node_id"]], node)
        |> Map.put(
          "cursor",
          if(root["frame_version"] == 11,
            do: "running",
            else: if(terminal?, do: "completed", else: "between_steps")
          )
        )

      r = put_root10(r, root)

      if terminal? do
        true = not Record.unresolved?(r["execution"])

        progress =
          r["execution"]["progress"]
          |> Budget.refund(p["elapsed_ms"])
          |> Budget.confirm_refund(now)

        {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "completed"))}
      else
        {:ok, r}
      end
    else
      complete_delegate10(r, root, node, p)
    end
  end

  defp mutate10(r, "tool_resolution", p, _now) do
    root = root10(r)
    batch = root["tool_batches"][batch_key10(p)]

    true =
      is_nil(batch["resolution"]) and
        Enum.all?(batch["calls"], fn {_, c} -> c["state"] == "settled" end)

    calls = ExAgent.Continuation.ToolEvidence.calls(r, batch)

    controls =
      Enum.map(calls, fn call ->
        c = batch["calls"][call.tool_call_id]
        {call.tool_name, part10(c["result"]).status, c["control"]["retry"], c["control"]["error"]}
      end)

    {counts, error} =
      ExAgent.Continuation.ToolEvidence.reduce(
        controls,
        root["children"][p["run_id"]]["frame"]["tool_retries"],
        batch["limits"]
      )

    true = root["frame_version"] == 11 or is_nil(error)

    root =
      root
      |> put_in(["tool_batches", batch_key10(p), "resolution"], %{
        "tool_retries" => counts,
        "error" =>
          if(is_map(error), do: error, else: ExAgent.Continuation.ToolEvidence.error(error))
      })
      |> put_in(["children", p["run_id"], "frame", "tool_retries"], counts)

    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, "batch_consume", p, _now) do
    root = root10(r)
    batch = root["tool_batches"][batch_key10(p)]

    true =
      not is_nil(batch["resolution"]) and is_nil(batch["resolution"]["error"]) and
        is_nil(batch["consumption"])

    calls = ExAgent.Continuation.ToolEvidence.calls(r, batch)
    parts = Enum.map(calls, &part10(batch["calls"][&1.tool_call_id]["result"]))
    request = %ExAgent.Message.Request{parts: parts}
    node = root["children"][p["run_id"]]
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])

    consumption = %{
      "history_index" => length(messages),
      "returns_hash" => elem(Outcome.hash(ExAgent.Message.to_json([request])), 1)
    }

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [request]))
      |> put_in(["frame", "cursor"], "request")
      |> put_in(["frame", "outcomes"], %{})

    root =
      root
      |> put_in(["tool_batches", batch_key10(p), "consumption"], consumption)
      |> put_in(["children", p["run_id"]], node)

    {:ok, put_root10(r, root)}
  end

  # A gated refusal is a trusted observation, like a host control. The
  # certificate independently checks the persisted position and effects.
  defp mutate10(r, "node_fail", p, _now) do
    root = root10(r)
    node = root["children"][p["node_id"]]
    true = node["status"] == "running" and node["link"]["kind"] == "step"

    error =
      case Map.fetch(p, "admission") do
        {:ok, cause} -> ToolEvidence.admission_error(cause)
        :error -> ToolEvidence.steps_error10(node["frame"]["limits"]["max_steps"])
      end

    node =
      node
      |> Map.put("status", "failed")
      |> Map.put("error", error)

    r = put_root10(r, put_in(root, ["children", p["node_id"]], node))
    true = ToolEvidence.terminal_admission10?(r, node)
    {:ok, r}
  end

  defp mutate10(r, "node_suspend", p, _now) do
    root = root10(r)
    execution = r["execution"]
    true = root["frontier"]["state"] == "draining" and root["frontier"]["reason"] == "approval"
    true = root["children"][p["node_id"]]["status"] == "running"

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["parent_run_id"] != p["node_id"] or n["status"] in ~w(suspended completed) or
          (root["frame_version"] == 11 and n["status"] in ~w(failed cancelled))
      end)

    true =
      Enum.all?(execution["effects"], fn {id, effect} ->
        effect["intent"]["payload"]["run_id"] != p["node_id"] or
          effect["state"] == "confirmed" or Retry.retired?(execution, id)
      end)

    true =
      Enum.all?(root["tool_batches"], fn {_, b} ->
        b["run_id"] != p["node_id"] or
          Enum.all?(b["calls"], fn {_, c} -> c["state"] in ~w(approval child settled) end)
      end)

    {:ok, put_root10(r, put_in(root, ["children", p["node_id"], "status"], "suspended"))}
  end

  defp mutate10(r, "pause", p, now) do
    root = root10(r)
    true = root["frontier"]["state"] == "draining" and root["frontier"]["reason"] == "approval"
    true = Record.counter?(p["elapsed_ms"])

    true =
      Enum.all?(root["children"], fn {_, n} ->
        n["status"] in ~w(suspended completed) or
          (root["frame_version"] == 11 and n["status"] in ~w(failed cancelled))
      end)

    true = not Record.unresolved?(r["execution"])

    approvals =
      for {_, b} <- root["tool_batches"],
          {id, c} <- b["calls"],
          c["state"] == "approval",
          into: %{} do
        child = root["children"][b["run_id"]]

        aid =
          "approval-" <> elem(Record.digest([b["run_id"], b["request_id"], "approval", id]), 1)

        {:ask, rule} = Frame.permission10(r, b["run_id"], b["request_id"], c["binding"])

        binding =
          c["binding"]
          |> Map.take(~w(tool_name args schema_hash))
          |> Map.merge(%{
            "id" => aid,
            "run_id" => b["run_id"],
            "call_id" => id,
            "definition" => child["definition"],
            "policy" => child["policy"],
            "requested_revision" => r["revision"] + 1
          })
          |> Approval.bind_rule(rule)

        {:ok, approval} = Approval.new(binding)

        {aid, approval}
      end

    true = map_size(approvals) > 0
    old = Map.get(r["execution"]["progress"], "approvals", %{})
    true = MapSet.disjoint?(MapSet.new(Map.keys(old)), MapSet.new(Map.keys(approvals)))
    root = put_in(root, ["frontier", "state"], "quiescent")
    r = put_root10(r, root)

    progress =
      r["execution"]["progress"]
      |> Map.put("approvals", Map.merge(old, approvals))
      |> Budget.refund(p["elapsed_ms"])
      |> Budget.confirm_refund(now)

    {:ok, pause_execution(put_in(r, ["execution", "progress"], progress), p)}
  end

  defp mutate10(r, "frontier_open", _p, _now) do
    root = root10(r)
    true = root["frontier"]["state"] == "quiescent"

    true =
      Enum.all?(r["execution"]["progress"]["approvals"], fn {_, a} -> Approval.decided?(a) end)

    root =
      root
      |> put_in(["frontier", "state"], "open")
      |> put_in(["frontier", "reason"], nil)
      |> update_in(["children"], fn children ->
        Map.new(children, fn {id, n} ->
          {id, if(n["status"] == "suspended", do: %{n | "status" => "running"}, else: n)}
        end)
      end)

    # Approvals do not themselves dispatch calls or authorize callback replay.
    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, "flow_select_begin", _p, _now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "idle" and
        root["frontier"]["state"] == "open"

    {:ok, put_root10(r, put_in(root, ["flow", "phase"], "selecting"))}
  end

  defp mutate10(r, "flow_select", p, _now) do
    root = root10(r)
    true = root["frame_version"] == 11 and root["flow"]["phase"] == "selecting"
    ids = Enum.map(root["binding"]["steps"], & &1["id"])
    selected = p["selected"]

    true =
      is_list(selected) and selected != [] and selected === Enum.filter(ids, &(&1 in selected))

    true =
      (root["binding"]["kind"] == "parallel" and selected === ids) or
        (root["binding"]["kind"] == "router" and length(selected) == 1)

    root =
      root
      |> put_in(["flow", "phase"], "running")
      |> put_in(["flow", "selected"], selected)
      |> Map.put("cursor", "running")

    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, "flow_branch_done", p, _now) do
    root = root10(r)
    true = root["frame_version"] == 11 and Frame.branch_closable11?(r, p["branch_id"])
    fatal = root["flow"]["failures"][p["branch_id"]]

    ids =
      root["children"]
      |> Enum.filter(fn {id, _} -> Frame.branch_id11(root, id) == p["branch_id"] end)
      |> Enum.map(&elem(&1, 0))

    children =
      Map.new(root["children"], fn {id, n} ->
        {id,
         if id in ids and n["status"] not in ~w(completed failed) do
           n
           |> Map.put("status", if(n["link"]["kind"] == "step", do: "failed", else: "cancelled"))
           |> Map.put("error", fatal["error"])
           |> append_veto_returns11(root, id, fatal)
         else
           n
         end}
      end)

    batches =
      Map.new(root["tool_batches"], fn {id, b} ->
        calls =
          if b["run_id"] in ids,
            do:
              Map.new(b["calls"], fn {cid, c} ->
                {cid,
                 if(c["state"] == "settled",
                   do: c,
                   else: c |> Map.put("state", "blocked") |> Map.put("blocked_by", "fatal")
                 )}
              end),
            else: b["calls"]

        {id, Map.put(b, "calls", calls)}
      end)

    root = root |> Map.put("children", children) |> Map.put("tool_batches", batches)
    {:ok, put_root10(r, root)}
  end

  defp mutate10(r, "flow_merge_begin", _p, _now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "running" and
        Frame.terminal_branches11?(root)

    true = root["frontier"]["state"] == "open" and not Record.unresolved?(r["execution"])
    true = root["binding"]["failure_policy"] == "collect" or root["flow"]["failures"] == %{}
    {:ok, put_root10(r, put_in(root, ["flow", "phase"], "merging"))}
  end

  defp mutate10(r, "flow_merge", p, now) do
    root = root10(r)

    true =
      root["frame_version"] == 11 and root["flow"]["phase"] == "merging" and
        Frame.terminal_branches11?(root)

    true = Record.counter?(p["elapsed_ms"])
    {:ok, result} = JSON.normalize(p["result"])

    true =
      result === p["result"] and
        byte_size(Jason.encode!(result)) <= root["binding"]["max_result_bytes"]

    root =
      root
      |> put_in(["flow", "phase"], "completed")
      |> put_in(["flow", "result"], result)
      |> Map.put("cursor", "completed")

    r = put_root10(r, root)
    true = not Record.unresolved?(r["execution"])

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "completed"))}
  end

  defp mutate10(r, "flow_host_failed", p, now) do
    root = root10(r)
    true = root["frame_version"] == 11 and root["flow"]["phase"] in ~w(selecting merging)
    true = Record.counter?(p["elapsed_ms"]) and Frame.host_closable11?(r)
    true = not is_nil(p["error"]) and ExAgent.Continuation.ToolEvidence.error?(p["error"])
    true = ExAgent.Retention.marker!(p["marker"]) === p["marker"]
    true = p["error"]["omitted"] === p["marker"]

    true =
      is_nil(p["marker"]) or
        (root["flow"]["phase"] == "merging" and p["marker"]["boundary"] == "output" and
           p["marker"]["limit"] === root["binding"]["max_result_bytes"] and
           p["marker"]["bytes"] > p["marker"]["limit"])

    phase = root["flow"]["phase"]

    root =
      root
      |> put_in(["flow", "phase"], "failed")
      |> put_in(["flow", "host_error"], %{"phase" => phase, "error" => p["error"]})
      |> put_in(["flow", "result_omitted"], p["marker"])
      |> Map.put("cursor", "failed")
      |> Map.put("frontier", %{
        "epoch" => root["frontier"]["epoch"] + 1,
        "state" => "quiescent",
        "reason" => "fatal",
        "fatal" => %{"kind" => "root", "error" => p["error"]}
      })

    r = put_root10(r, root)

    progress =
      r["execution"]["progress"] |> Budget.refund(p["elapsed_ms"]) |> Budget.confirm_refund(now)

    {:ok, put_execution(r, release(%{r["execution"] | "progress" => progress}, "failed"))}
  end

  defp mutate10(_, _, _, _), do: {:error, :unsupported_operation}

  # The Store and the authorized model preflight derive the same candidate
  # from the saved intent. The command carries no host-computed tree or usage.
  @doc false
  def reconcile_workflow_model(r, p, now) do
    e = r["execution"]

    with true <- Record.exact?(p, ~w(effect_id response model_data)),
         true <- e["state"] == "uncertain" or {:error, :invalid_transition},
         false <- Retry.retired?(e, p["effect_id"]),
         %{"state" => "running", "intent" => %{"kind" => "model"}} <-
           e["effects"][p["effect_id"]],
         {:ok, [%ExAgent.Message.Response{} = response]} <-
           ExAgent.Message.from_json(p["response"]),
         {:ok, _} <- ModelRecovery.response_json(response) do
      next = confirm_workflow_model(r, p["effect_id"], response, p["model_data"])
      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      {:error, :invalid_transition} = error -> error
      _ -> {:error, :invalid_model_reconciliation}
    end
  rescue
    _ -> {:error, :invalid_model_reconciliation}
  end

  defp confirm_workflow_model(r, id, response, model_data) do
    root = root10(r)
    effect = r["execution"]["effects"][id]
    %{"kind" => "model", "call_id" => request, "payload" => %{"run_id" => run}} = effect["intent"]
    node = root["children"][run]

    true = effect["state"] == "running" and node["status"] == "running"
    true = node["frame"]["cursor"] == "request" and node["frame"]["model_request_id"] == request
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    true = length(messages) == effect["intent"]["payload"]["history_index"]

    slot =
      case node["frame"]["limits"] do
        %{"max_history_bytes" => history_limit, "max_payload_bytes" => payload_limit} ->
          {:ok, slot} =
            ExAgent.Retention.durable_slots(messages, response, run, history_limit, payload_limit)

          slot

        _ ->
          node["frame"]["tool_return_bytes"]
      end

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [response]))
      |> put_in(["frame", "model_data"], model_data)
      |> put_in(["frame", "cursor"], "response")
      |> put_in(["frame", "tool_return_bytes"], slot)

    scope =
      update_in(root["scope"], ["operations"], fn ops ->
        Enum.map(ops, fn op ->
          if op["id"] == ["model", request] and op["run_id"] == run,
            do: contribution10(op, response.usage, true),
            else: op
        end)
      end)

    r
    |> put_root10(root |> put_in(["children", run], node) |> Map.put("scope", scope))
    |> put_in(["execution", "effects", id], %{
      effect
      | "state" => "confirmed",
        "outcome" => Outcome.model(response, model_data)
    })
  end

  defp append_veto_returns11(node, root, id, %{"kind" => "output", "run_id" => id} = fatal) do
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])

    {:ok, [message]} =
      ExAgent.Message.from_json(root["output_resolutions"][fatal["request_id"]]["parts"])

    put_in(node, ["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [message]))
  end

  defp append_veto_returns11(node, _, _, _), do: node

  # The persisted denial of the call's exact binding, or nil.
  defp reviewer_denial10(r, p, call) do
    {:ok, hash} = Record.digest([p["run_id"], p["request_id"], "approval", p["call_id"]])
    approval = get_in(r, ["execution", "progress", "approvals", "approval-" <> hash])

    if Approval.denied?(approval) and
         Map.take(approval, ~w(tool_name args schema_hash)) ===
           Map.take(call["binding"] || %{}, ~w(tool_name args schema_hash)),
       do: approval
  end

  defp complete_delegate10(r, root, node, p) do
    target = %{
      "run_id" => node["parent_run_id"],
      "request_id" => node["link"]["parent_request_id"],
      "call_id" => node["link"]["call_id"]
    }

    call = call10(root, target)
    true = call["state"] == "child" and is_nil(call["raw"])

    tool_call = %ExAgent.Message.Part.ToolCall{
      tool_name: node["link"]["tool_name"],
      tool_call_id: node["link"]["call_id"]
    }

    {:ok, raw} = ExAgent.Continuation.ToolEvidence.child_raw10(node, tool_call)

    root =
      root
      |> put_in(["children", p["node_id"]], node)
      |> put_call10(target, %{call | "raw" => raw})
      |> observe10(target, raw["result"])

    {:ok, put_root10(r, root)}
  end

  defp root10(r), do: r["execution"]["progress"]["runtime"]

  defp put_root10(r, root) do
    root = Frame.with_scope(root, root["scope"])

    root =
      update_in(root, ["children"], fn children ->
        Map.new(children, fn {id, child} ->
          {id, put_in(child, ["snapshot", "usage"], Frame.usage10(root["scope"], id))}
        end)
      end)

    put_in(r, ["execution", "progress", "runtime"], root)
  end

  defp retry_dispatch10(root, payload, _, _, nil), do: {root, payload}

  defp retry_dispatch10(root, payload, p, id, %{"accept_duplicate_risk" => false} = plan) do
    run = p["run_id"]
    request = p["request_id"]
    original = plan["original_effect_id"]
    true = payload["effect"] == "read" and payload["idempotency_key"] === plan["idempotency_key"]
    usage = ExAgent.Message.Usage.qualify(nil)
    operation = tool_contribution10(root, p, original, usage)

    scope =
      root["scope"]
      |> update_in(["operations"], &(&1 ++ [operation]))
      |> update_in(
        ["retry_batches"],
        &(&1 ++ [%{"id" => id, "run_id" => run, "request_id" => request}])
      )
      |> count10(ancestors10(root["scope"], run), "tools", 1)

    {Map.put(root, "scope", scope), Map.put(payload, "retry_of", original)}
  end

  defp batch_key10(p), do: ExAgent.Continuation.ToolEvidence.key(p["run_id"], p["request_id"])
  defp call10(root, p), do: root["tool_batches"][batch_key10(p)]["calls"][p["call_id"]]

  defp put_call10(root, p, call),
    do: put_in(root, ["tool_batches", batch_key10(p), "calls", p["call_id"]], call)

  defp part10(bytes) do
    {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} =
      ExAgent.Message.from_json(bytes)

    true = Outcome.encode(part) === bytes
    part
  end

  defp observe10(root, p, bytes) do
    id = ExAgent.Continuation.ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])
    # ToolReturn history deliberately omits usage. The fenced outcome command
    # carries the independent input observation; no wrapper or replay reapplies it.
    {observation, usage} =
      if Map.has_key?(p, "observation") do
        observation = p["observation"]
        true = is_nil(p["usage"])
        true = ExAgent.Continuation.ToolEvidence.observation?(observation)
        true = observation["origin"] == "tool_return"
        true = observation["application"]["status"] == "rejected"
        true = p["control"]["retry"] === false
        true = p["control"]["error"]["code"] == "invalid_tool_result"
        {observation, nil}
      else
        input = if is_nil(p["usage"]), do: nil, else: ExAgent.Message.Usage.from_map!(p["usage"])
        {observation, usage, nil} = ExAgent.Continuation.ToolEvidence.observe(input)
        {observation, usage}
      end

    {root, observation} =
      if is_nil(usage) do
        {root, observation}
      else
        source = call10(root, p)["source"]
        effect = if source["kind"] == "effect", do: source["id"]
        operation = tool_contribution10(root, p, effect, usage)

        root = update_in(root, ["scope", "operations"], &(&1 ++ [operation]))

        application = %{
          "status" => "contributed",
          "complete" => operation["complete"],
          "ancestors" => operation["ancestors"]
        }

        {root, Map.put(observation, "application", application)}
      end

    root
    |> put_in(
      ["tool_batches", batch_key10(p), "observations", id],
      observation
    )
    |> put_in(["children", p["run_id"], "frame", "outcomes", p["call_id"]], bytes)
  end

  defp tool_contribution10(root, p, effect, usage) do
    run = p["run_id"]

    contribution10(
      %{
        "id" => ToolEvidence.scope_usage_id(run, p["request_id"], p["call_id"], effect),
        "run_id" => run,
        "usage" => nil,
        "terminal_usage" => nil,
        "complete" => false,
        "ancestors" => Map.new(ancestors10(root["scope"], run), &{&1, nil})
      },
      usage,
      false
    )
  end

  defp contribution10(operation, usage, confirmed_nil) do
    alias ExAgent.Message.Usage

    if not is_nil(usage) do
      :ok = Usage.validate(usage)
      :ok = ExAgent.Retention.usage_error(usage)
    end

    data = if is_nil(usage), do: nil, else: Usage.to_map(Usage.qualify(usage))

    %{
      operation
      | "usage" => data,
        "terminal_usage" => data,
        "complete" => if(is_nil(usage), do: confirmed_nil, else: Usage.complete?(usage)),
        "ancestors" => Map.new(operation["ancestors"], fn {id, _} -> {id, data} end)
    }
  end

  # Retrospective thresholds use the existing pure checks. Already admitted
  # requests/tools are never readmitted when confirming outcomes or wrappers.
  defp resources10(root, run, admission) do
    alias ExAgent.UsageLimits

    Enum.each(ancestors10(root["scope"], run), fn id ->
      limits = ExAgent.Continuation.Authority.limits_load(limits10(root, id))
      node = root["scope"]["nodes"][id]
      {:ok, usage} = ExAgent.Continuation.ScopeLedger.usage(root["scope"], id)

      check = if admission == :request, do: limits, else: %{limits | request_limit: nil}
      :ok = UsageLimits.check_ledger_request(check, usage, node["requests"])

      case admission do
        {:batch, count} -> :ok = UsageLimits.check_tool_calls(limits, node["tools"], count)
        :reserved -> :ok = UsageLimits.check_tool_calls(limits, node["tools"], 0)
        :request -> :ok
      end

      if limits.accounting == :estimated and UsageLimits.metric_limits?(limits) do
        true =
          Enum.any?(ancestors10(root["scope"], id), fn ancestor ->
            is_integer(limits10(root, ancestor)["request_limit"])
          end)
      end
    end)

    :ok
  end

  defp limits10(root, id),
    do:
      if(id == root["run_id"],
        do: root["authority"][id]["usage"],
        else: root["children"][id]["frame"]["limits"]["usage"]
      )

  defp ancestors10(scope, id) do
    case scope["nodes"][id]["parent_run_id"] do
      nil -> [id]
      parent -> ancestors10(scope, parent) ++ [id]
    end
  end

  defp count10(scope, ids, field, count),
    do: Enum.reduce(ids, scope, fn id, s -> update_in(s, ["nodes", id, field], &(&1 + count)) end)

  # A run a cancel or expire closed takes evidence, never a new attempt.
  defp retry_effect(r, payload, actor, now, operation_id) do
    with false <- expired?(r["execution"], now),
         nil <- Record.closing(r),
         {:ok, execution} <- Retry.authorize(r, payload, actor, now, operation_id) do
      next = %{r | "execution" => execution}

      next =
        if payload["accept_duplicate_risk"], do: next, else: prepare_read_retry(next, payload)

      {:ok, put_in(next, ["execution", "state"], settled(next, now))}
    else
      true -> {:error, :expired}
      state when is_binary(state) -> {:error, :invalid_transition}
      {:error, _} = error -> error
    end
  end

  defp prepare_read_retry(r, %{"binding" => binding, "request_id" => request}) do
    run = binding["node_id"]
    root = root10(r)
    call = r["execution"]["effects"][binding["effect_id"]]["intent"]["call_id"]

    if root["frame_version"] in [10, 11] do
      target = %{"run_id" => run, "request_id" => request, "call_id" => call}
      current = call10(root, target)
      put_root10(r, put_call10(root, target, %{current | "state" => "prepared", "source" => nil}))
    else
      node = Frame.node(root, run)
      node = update_in(node["outcomes"], &Map.delete(&1, call))
      put_in(r, ["execution", "progress", "runtime"], Frame.put_node(root, run, node))
    end
  end

  defp acknowledge_history(r, payload, actor, now) do
    with true <- Record.exact?(payload, ~w(evidence_hash allow_evidence_deletion)),
         true <- payload["allow_evidence_deletion"] === true,
         true <- r["execution"]["state"] in ~w(completed failed denied expired cancelled),
         %{evidence_hash: hash} <- Retry.summary(r["execution"]),
         true <- hash === payload["evidence_hash"] do
      ack = %{"version" => 1, "evidence_hash" => hash, "actor_id" => actor, "at" => now}
      {:ok, put_in(r, ["execution", "progress", "historical_retention_ack"], ack)}
    else
      _ -> {:error, :invalid_history_acknowledgement}
    end
  end

  defp retained_history(execution),
    do:
      if(Retry.retention_blocked?(execution),
        do: {:error, :historical_uncertainty_retained},
        else: :ok
      )

  defp adopted_start(record, execution) do
    case Record.adopted_binding(record) do
      nil ->
        :ok

      binding ->
        runtime = execution["progress"]["runtime"]
        actual = Map.take(execution, ~w(definition policy model_ref))
        actual = Map.put(actual, "handoff_policies", HandoffJournal.policy_references(runtime))
        if actual == binding, do: :ok, else: {:error, :continuation_adoption_required}
    end
  end

  defp valid_pause_approvals?(r, approvals, deferred?) do
    previous = Map.get(r["execution"]["progress"], "approvals", %{})
    added = Map.drop(approvals, Map.keys(previous))

    (map_size(added) > 0 or deferred?) and
      Enum.all?(previous, fn {id, value} -> approvals[id] === value end) and
      Enum.all?(added, fn {_, a} ->
        is_nil(a["decision"]) and a["requested_revision"] == r["revision"] + 1
      end)
  end

  defp delegation_phase?(
         %{"outcome" => nil} = child,
         %{"status" => "succeeded", "data" => %{"phase" => "raw"} = data},
         part
       ) do
    raw = %{part | content: child["result"], usage: nil, payload_omitted: nil}
    Outcome.hash(raw) == {:ok, data["raw_hash"]} and data["raw_hash"] === data["result_hash"]
  end

  defp delegation_phase?(
         %{"outcome" => %{"status" => "succeeded", "data" => %{"phase" => "raw"} = old}},
         %{"status" => status, "data" => %{"phase" => "final"} = data},
         part
       ),
       do:
         old["raw_hash"] === data["raw_hash"] and Outcome.final_status?("succeeded", status, part)

  defp delegation_phase?(_, _, _), do: false

  # A decision is per call and never terminal: the run is ready once nothing
  # is open. Plain approve/deny keep the 2.x three-key payload; an edit adds
  # `args` and a denial may add `message`.
  defp decide(r, p, actor_id, now) do
    e = r["execution"]
    approval = get_in(e, ["progress", "approvals", p["approval_id"]])
    extra = Map.drop(p, ~w(approval_id payload_hash decision))

    cond do
      not decision_payload?(p, extra) ->
        {:error, :invalid_command}

      e["state"] != "pending" ->
        {:error, :invalid_transition}

      expired?(e, now) ->
        {:error, :expired}

      not is_map(approval) or approval["payload_hash"] != p["payload_hash"] ->
        {:error, :approval_mismatch}

      not is_nil(approval["decision"]) ->
        {:error, :decision_conflict}

      true ->
        check =
          case extra do
            %{"args" => args} -> Frame.check_approval_edit(r, approval, args)
            _ -> :ok
          end

        with :ok <- check do
          {:ok, decision} = Approval.decision(p["decision"], actor_id, now, extra)
          e = put_in(e, ["progress", "approvals", p["approval_id"], "decision"], decision)
          {:ok, put_execution(r, %{e | "state" => if(open?(e), do: "pending", else: "ready")})}
        end
    end
  end

  defp decision_payload?(p, extra) do
    Record.exact?(p, ~w(approval_id payload_hash decision) ++ Map.keys(extra)) and
      case {p["decision"], extra} do
        {decision, extra} when decision in ~w(approve deny) and extra == %{} -> true
        {"approve", %{"args" => args}} when map_size(extra) == 1 -> is_map(args)
        {"deny", %{"message" => message}} when map_size(extra) == 1 -> Approval.message?(message)
        _ -> false
      end
  end

  # Where a run goes once an administrative write leaves nothing unconfirmed:
  # a run a cancel or expire closed stays closed; an open deferral waits in the
  # inbox (`supply_result` needs a pending run, and `expire` closes it past the
  # deadline); with nothing open, a run past its deadline expires as `recover`
  # does and any other is ready.
  defp settled(r, now) do
    e = r["execution"]

    cond do
      unresolved?(e) -> "uncertain"
      closing = Record.closing(r) -> closing
      Deferral.count(e) > 0 -> "pending"
      expired?(e, now) -> "expired"
      true -> "ready"
    end
  end

  # Undecided approvals or open deferrals keep a paused run pending.
  defp open?(e),
    do: Approval.pending_count(e["progress"]) > 0 or Deferral.count(e) > 0

  defp approvals_not_regressed(_, :delete, _), do: :ok
  defp approvals_not_regressed(_, _, operation) when operation in ~w(start decide), do: :ok

  defp approvals_not_regressed(old, new, operation) do
    previous = Map.get(old["execution"]["progress"], "approvals", %{})
    current = Map.get(new["execution"]["progress"], "approvals", %{})

    if is_map(current) and
         (operation == "pause" or Enum.sort(Map.keys(current)) == Enum.sort(Map.keys(previous))) and
         Enum.all?(previous, fn {id, approval} -> current[id] === approval end),
       do: :ok,
       else: {:error, :approval_regressed}
  end

  defp budget_not_regressed(_, :delete, _), do: :ok

  defp budget_not_regressed(old, new, "tool_interrupted"),
    do: budget_not_regressed(old, new, "recover")

  defp budget_not_regressed(old, new, op) when op in ~w(step_output node_fail) do
    operation =
      if new["execution"]["state"] in ~w(completed failed), do: "finish", else: "node_checkpoint"

    budget_not_regressed(old, new, operation)
  end

  defp budget_not_regressed(old, new, operation)
       when operation in ~w(flow_merge flow_host_failed release_claim job_refuse_request),
       do: budget_not_regressed(old, new, "finish")

  defp budget_not_regressed(old, new, operation) do
    if Budget.transition?(old["execution"]["progress"], new["execution"]["progress"], operation),
      do: :ok,
      else: {:error, :active_budget_regressed}
  end

  defp snapshot_not_regressed(_, :delete), do: :ok

  defp snapshot_not_regressed(old, new) do
    if is_map(new["snapshot"]) and
         Map.get(new["snapshot"], "revision", 0) >= Map.get(old["snapshot"], "revision", 0),
       do: :ok,
       else: {:error, :snapshot_revision_regressed}
  end

  defp reused_attempt?(r, p),
    do: Enum.any?(r["receipts"], fn {_, receipt} -> receipt["attempt_id"] == p["attempt_id"] end)

  defp claim_window?("lease_ms", duration, _now), do: Lease.duration?(duration)

  defp claim_window?("lease_until", until_ms, now),
    do: Record.timestamp?(until_ms) and until_ms > now

  defp worker(r, p, fields, now, mode \\ :live) do
    e = r["execution"]

    cond do
      not Record.exact?(p, ~w(owner_id attempt_id fence) ++ fields) ->
        {:error, :invalid_command}

      e["state"] != "claimed" or Enum.any?(~w(owner_id attempt_id fence), &(p[&1] !== e[&1])) ->
        {:error, :stale_owner}

      e["lease_until"] <= now and
          not (mode == :finish_at_deadline and Lease.deadline_reached?(e, now)) ->
        {:error, :lease_expired}

      true ->
        :ok
    end
  end

  defp pause_fields(payload, fields) do
    if OpenTelemetry.valid_span_ids?(payload["pause_trace"]),
      do: ["pause_trace" | fields],
      else: fields
  end

  defp pause_execution(r, payload) do
    execution = Map.merge(release(r["execution"], "pending"), Map.take(payload, ["pause_trace"]))
    put_execution(r, execution)
  end

  defp expired?(e, now),
    do: Enum.any?(~w(deadline_at expires_at), &(is_integer(e[&1]) and e[&1] <= now))

  defp close_state(e, terminal) do
    if Record.closed_effects?(%{e | "state" => terminal}), do: terminal, else: "uncertain"
  end

  defp earlier(nil, b), do: b
  defp earlier(a, nil), do: a
  defp earlier(a, b), do: min(a, b)

  defp unresolved?(e),
    do: Record.unresolved?(e)

  defp no_running(r),
    do: if(unresolved?(r["execution"]), do: {:error, :execution_uncertain}, else: :ok)

  defp effect_running(r, id) do
    case r["execution"]["effects"][id] do
      %{"state" => "running"} -> :ok
      _ -> {:error, :invalid_effect}
    end
  end

  defp effect_unresolved(r, id) do
    execution = r["execution"]

    if Retry.active_uncertain?(execution, id, execution["effects"][id]),
      do: :ok,
      else: {:error, :invalid_effect}
  end

  defp save_reconciliation(r, p, now) do
    r = save_outcome(r, p)
    {:ok, put_in(r, ["execution", "state"], settled(r, now))}
  end

  defp save_outcome(r, p) do
    r =
      r |> Map.put("snapshot", p["snapshot"]) |> put_in(["execution", "progress"], p["progress"])

    r =
      r
      |> put_in(["execution", "effects", p["effect_id"], "state"], "confirmed")
      |> put_in(["execution", "effects", p["effect_id"], "outcome"], p["outcome"])

    if p["outcome"]["status"] == "unknown",
      do: put_execution(r, release(r["execution"], "uncertain")),
      else: r
  end

  defp release(e, state) do
    e = if state in ~w(pending ready), do: e, else: Map.delete(e, "pause_trace")

    %{
      e
      | "state" => state,
        "owner_id" => nil,
        "attempt_id" => nil,
        "lease_until" => nil,
        "fence" => e["fence"] + 1
    }
  end

  defp put_execution(r, e), do: %{r | "execution" => e}
end
