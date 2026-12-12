defmodule ExAgent.Continuation.Transition do
  @moduledoc false
  alias ExAgent.Continuation.{
    Budget,
    Capabilities,
    Deferral,
    Frame,
    GuardrailEvidence,
    HandoffJournal,
    Lease,
    Record
  }

  alias ExAgent.Continuation.Transition.{
    Checkpoints,
    Effects,
    Inbox,
    Lifecycle,
    Workflow,
    WorkflowModel
  }

  alias ExAgent.Tool.JSON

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
         # The command is already plain JSON with unique binary keys.
         # Keep canonical order for the digest. Key order cannot affect length.
         {:ok, encoded} <- Jason.encode_to_iodata(command, maps: :strict) do
      cond do
        IO.iodata_length(encoded) <= Record.max_bytes() -> {:ok, command}
        command["operation"] == "supply_result" -> {:error, :record_limit}
        true -> {:error, :invalid_command}
      end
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
           Lifecycle.initial_execution(p["execution"], now, operation == "create_cancelled"),
         {:ok, _} <- Record.execution_snapshot(p["snapshot"], key, execution),
         true <- operation != "create_cancelled" or Lifecycle.aborted_execution?(execution) do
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
       do: Lifecycle.cancel(r, payload, history)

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
           else: Inbox.decide(r, command["payload"], command["actor_id"], now)

      operation when operation in ~w(cancel expire) ->
        reduce(r, operation, command["payload"], now)

      "delete" ->
        if r["execution"]["state"] in ~w(completed failed cancelled expired),
          do: reduce(r, "delete", command["payload"], now),
          else: {:error, :active_or_retained}

      "reconcile_model" ->
        reconcile_workflow_model(r, command["payload"], now)

      "reconcile_tool" ->
        Effects.reconcile_tool(r, command["payload"], now)

      "retry_effect" ->
        Effects.retry_effect(
          r,
          command["payload"],
          command["actor_id"],
          now,
          command["operation_id"]
        )

      "acknowledge_history" ->
        Lifecycle.acknowledge_history(r, command["payload"], command["actor_id"], now)

      "reconcile" ->
        Capabilities.reject(:manual_reconcile)

      operation
      when operation in ~w(reset_snapshot job_refuse_request job_hold_request adopt) ->
        {:error, :unsupported_operation}

      operation ->
        Workflow.reduce(r, operation, command["payload"], now)
    end
  end

  # Composition records have only the published Frame10/11 grammar above.
  defp reduce_command(%{"record_version" => 2}, _, _),
    do: {:error, :unsupported_operation}

  defp reduce_command(r, %{"operation" => "decide"} = command, now),
    do: Inbox.decide(r, command["payload"], command["actor_id"], now)

  defp reduce_command(r, %{"operation" => "retry_effect"} = command, now),
    do:
      Effects.retry_effect(
        r,
        command["payload"],
        command["actor_id"],
        now,
        command["operation_id"]
      )

  defp reduce_command(r, %{"operation" => "supply_input"} = command, now),
    do: Inbox.supply_input(r, command, now)

  defp reduce_command(r, %{"operation" => "acknowledge_history"} = command, now),
    do: Lifecycle.acknowledge_history(r, command["payload"], command["actor_id"], now)

  defp reduce_command(r, %{"operation" => "reconcile_tool", "payload" => payload}, now),
    do: Effects.reconcile_tool(r, payload, now)

  defp reduce_command(r, command, now),
    do: reduce(r, command["operation"], command["payload"], now)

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

    receipt =
      case delegated_tool_resolution(previous, command) do
        nil -> receipt
        resolution -> Map.put(receipt, "tool_resolution", resolution)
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
      with {:ok, record, receipt, bytes} <- encode_commit(record, key, command, receipt, previous) do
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

  # Finalization replaces a supplied outcome. Keep its pause type and the
  # target of a reconciliation in the receipt, without retaining its content.
  defp delegated_tool_resolution(
         %Record.Checked{record: %{"record_version" => 1, "execution" => execution}},
         %{"operation" => operation, "payload" => payload}
       )
       when operation in ~w(supply_result wake_timer reconcile reconcile_tool) do
    id = payload["effect_id"] || payload["binding"]["effect_id"]

    with %{"intent" => %{"kind" => "tool", "payload" => %{"run_id" => run}}} = effect <-
           execution["effects"][id],
         true <- Map.has_key?(Record.tree_children(execution), run) do
      deferred = if Deferral.deferred?(effect), do: effect["outcome"]["data"]

      status =
        if operation in ~w(supply_result wake_timer) and effect["outcome"]["status"] == "deferred",
          do: "supplied",
          else: "reconciled"

      %{
        "effect_id" => id,
        "status" => status,
        "deferral_kind" => deferred["kind"],
        "wake_at" => deferred["wake_at"]
      }
    else
      _ -> nil
    end
  end

  defp delegated_tool_resolution(_, _), do: nil

  defp encode_commit(record, key, %{"operation" => operation} = command, receipt, previous) do
    case Record.encode(record, key, previous) do
      {:error, :record_limit} when is_map_key(receipt, "tool_resolution") ->
        # Timeline evidence must never spend bytes needed to settle an effect.
        receipt = Map.delete(receipt, "tool_resolution")
        record = put_in(record, ["receipts", command["operation_id"]], receipt)
        encode_commit(record, key, command, receipt, previous)

      {:error, :record_limit} when operation == "batch_begin" ->
        required = byte_size(Jason.encode!(record)) + Record.cleanup_reserve_bytes(record)

        {:error,
         {:workflow_tool_batch_checkpoint_limit, required, Record.checkpoint_limit(record)}}

      {:ok, bytes} ->
        {:ok, record, receipt, bytes}

      {:error, _} = error ->
        error
    end
  end

  defp reduce(r, operation, p, now)
       when operation in ~w(start adopt claim release_claim job_refuse_request job_hold_request recover finish expire fence_admission reset_snapshot delete cancel),
       do: Lifecycle.reduce(r, operation, p, now)

  defp reduce(r, operation, p, now)
       when operation in ~w(checkpoint handoff node_checkpoint delegation_outcome),
       do: Checkpoints.reduce(r, operation, p, now)

  defp reduce(r, operation, p, now) when operation in ~w(pause supply_result wake_timer),
    do: Inbox.reduce(r, operation, p, now)

  defp reduce(r, operation, p, now)
       when operation in ~w(begin_effect outcome resolve_call finalize_call tool_interrupted reconcile reconcile_model),
       do: Effects.reduce(r, operation, p, now)

  defp reduce(_, _, _, _), do: {:error, :invalid_transition}

  @doc false
  defdelegate reconcile_workflow_model(record, payload, now), to: WorkflowModel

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
end
