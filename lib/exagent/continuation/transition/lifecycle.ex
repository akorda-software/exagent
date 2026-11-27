defmodule ExAgent.Continuation.Transition.Lifecycle do
  @moduledoc false

  alias ExAgent.Message

  alias ExAgent.Continuation.{
    Approval,
    Budget,
    Deferral,
    FailureEvidence,
    Frame,
    GuardrailEvidence,
    HandoffJournal,
    JobAdmission,
    Lease,
    Record,
    Retry
  }

  # A new run keeps the last receipt of each of the 64 most recent runs. Reuse
  # of their run/continuation IDs is rejected; older IDs are random 128-bit
  # values and an older command fails its revision CAS.
  def reduce(r, "start", %{"snapshot" => snapshot} = p, now) do
    with {:start, _} <-
           ExAgent.Store.FollowUps.consumption(%{"operation" => "start", "payload" => p}),
         {:ok, started} <- reduce(r, "start", Map.delete(p, "snapshot"), now) do
      {:ok, Map.put(started, "snapshot", snapshot)}
    else
      nil -> {:error, :invalid_start}
      {:error, _} = error -> error
    end
  end

  def reduce(r, "start", p, now) do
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

  def reduce(r, "adopt", binding, _now) do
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
  def reduce(r, "claim", %{"run_id" => run_id} = p, now) do
    if r["execution"]["run_id"] === run_id do
      reduce(r, "claim", Map.delete(p, "run_id"), now)
    else
      {:error, :continuation_conflict}
    end
  end

  def reduce(r, "claim", p, now) do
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
  def reduce(_, "release_claim", _, _), do: {:error, :invalid_transition}

  # The Jobs writer observed refusal at the request gate. A matching epoch
  # can close the effect-free frame at its deadline without extending the
  # lease. A lease lost before the deadline still requires recovery.
  def reduce(r, "job_refuse_request", p, now) do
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
  def reduce(r, "job_hold_request", p, now) do
    with :ok <- worker(r, p, ~w(refusal), now),
         true <- JobAdmission.job?(r) and JobAdmission.hold?(p["refusal"]) do
      {:ok, put_in(r, ~w(execution progress job_refusal), JobAdmission.hold(p["refusal"]))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_transition}
    end
  end

  def reduce(r, "recover", p, now) do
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

  def reduce(r, "finish", p, now) do
    with :ok <- worker(r, p, ~w(snapshot progress), now),
         true <- is_map(p["progress"]),
         {:ok, r} <- GuardrailEvidence.settle_stream(r, p["progress"]),
         :ok <- no_running(r),
         {:ok, state} <- GuardrailEvidence.finish_state(r, p["progress"], p["snapshot"]),
         true <- FailureEvidence.matches?(r, p["progress"], state) do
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

  def reduce(r, "expire", p, now) do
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

  def reduce(r, "fence_admission", p, _now) do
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

  def reduce(r, "reset_snapshot", p, _now) do
    if Record.exact?(p, ~w(snapshot)) and
         r["execution"]["state"] in ~w(completed failed denied expired cancelled) and
         Record.closed_effects?(r["execution"]) and is_map(p["snapshot"]) and
         p["snapshot"]["message_history"] == "[]" and
         p["snapshot"]["revision"] === r["snapshot"]["revision"] + 1 do
      r =
        put_in(
          r,
          ["execution", "progress"],
          Map.delete(r["execution"]["progress"], "failure_evidence")
        )

      {:ok, Map.put(r, "snapshot", p["snapshot"])}
    else
      {:error, :invalid_transition}
    end
  end

  def reduce(r, "delete", p, _now) do
    if Record.exact?(p, ~w(before)) and Record.timestamp?(p["before"]) and
         r["updated_at"] < p["before"] and
         r["execution"]["state"] in ~w(completed failed denied expired cancelled) and
         Record.closed_effects?(r["execution"]) and
         not Retry.retention_blocked?(r["execution"]),
       do: {:ok, :delete},
       else: {:error, :active_or_retained}
  end

  def reduce(r, "cancel", p, _now), do: cancel(r, p, nil)

  def initial_execution(e, now, terminal? \\ false)

  def initial_execution(e, now, terminal?) when is_map(e) do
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

  def initial_execution(_, _, _), do: {:error, :invalid_execution}

  defp initial_structural_cursor?(
         %{"frame_version" => 11, "binding" => %{"kind" => "map"}} = root
       ) do
    # Map creation certifies its execution order and inputs in the first CAS.
    root["cursor"] == "running" and root["flow"]["phase"] == "running" and
      root["children"] == %{} and root["tool_batches"] == %{} and
      root["output_resolutions"] == %{}
  end

  defp initial_structural_cursor?(root), do: root["cursor"] == "empty"

  def aborted_execution?(execution) do
    case execution["progress"] do
      %{"runtime" => %{"abort_frame_version" => _} = frame} = progress ->
        Record.exact?(progress, ~w(runtime)) and
          ExAgent.Continuation.Frame.valid_abort?(frame) and
          frame["run_id"] === execution["run_id"]

      _ ->
        false
    end
  end

  def cancel(r, p, history) do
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

  def acknowledge_history(r, payload, actor, now) do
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

  # Where a run goes once an administrative write leaves nothing unconfirmed:
  # a run a cancel or expire closed stays closed; an open deferral waits in the
  # inbox (`supply_result` needs a pending run, and `expire` closes it past the
  # deadline); with nothing open, a run past its deadline expires as `recover`
  # does and any other is ready.
  def settled(r, now) do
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
  def open?(e),
    do: Approval.pending_count(e["progress"]) > 0 or Deferral.count(e) > 0

  defp reused_attempt?(r, p),
    do: Enum.any?(r["receipts"], fn {_, receipt} -> receipt["attempt_id"] == p["attempt_id"] end)

  defp claim_window?("lease_ms", duration, _now), do: Lease.duration?(duration)

  defp claim_window?("lease_until", until_ms, now),
    do: Record.timestamp?(until_ms) and until_ms > now

  def worker(r, p, fields, now, mode \\ :live) do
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

  def expired?(e, now),
    do: Enum.any?(~w(deadline_at expires_at), &(is_integer(e[&1]) and e[&1] <= now))

  defp close_state(e, terminal) do
    if Record.closed_effects?(%{e | "state" => terminal}), do: terminal, else: "uncertain"
  end

  defp earlier(nil, b), do: b
  defp earlier(a, nil), do: a
  defp earlier(a, b), do: min(a, b)

  defp unresolved?(e),
    do: Record.unresolved?(e)

  def no_running(r),
    do: if(unresolved?(r["execution"]), do: {:error, :execution_uncertain}, else: :ok)

  def release(e, state) do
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

  def put_execution(r, e), do: %{r | "execution" => e}
end
