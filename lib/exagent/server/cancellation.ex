defmodule ExAgent.Server.Cancellation do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{Event, RunError, Store, UsageCoverage}
  alias ExAgent.Continuation.{Checkpoint, Record, ScopeLedger}
  alias ExAgent.Server.{ContinuationOps, EventStream, Fork, Lifecycle, Persistence, Queue, Turn}
  alias ExAgent.Store.FollowUps

  def abort_run(%{current: %{run_id: id}} = state, id) when is_binary(id),
    do: abort(state)

  def abort_run(state, id) when is_binary(id) do
    case Queue.cancel_queued(state, id) do
      {:ok, state} -> {:reply, :ok, Queue.drain(state)}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      :not_found -> abort_stored(state, id)
    end
  end

  def abort_run(state, _id),
    do: {:reply, {:error, :run_not_active}, state}

  def abort(%{continuation_checkpoint: token} = state)
      when not is_nil(token), do: {:reply, {:error, :checkpoint_pending}, state}

  def abort(%{current: nil, status: status, continuation_reference: %{run_id: id}} = state)
      when status in [:paused, :blocked],
      do: abort_stored(state, id)

  def abort(%{continuation_config: config} = state)
      when not is_nil(config) do
    if state.current && state.current.progress[:continuation_checkpoint] do
      {:reply, {:error, :checkpoint_pending}, state}
    else
      abort_continuation(state)
    end
  end

  def abort(%{current: nil} = state), do: {:reply, :ok, state}

  def abort(state), do: Turn.abort_active(state)

  def abort_conversation(state) do
    case abort(state) do
      {:reply, result, state} when result in [:ok, {:error, :run_not_active}] ->
        reply =
          with {:ok, _} <- FollowUps.access(state.store, {:cancel_all, state.agent_id}), do: :ok

        {:reply, reply, state}

      result ->
        result
    end
  end

  def stale_lease(state) do
    case external_cancellation(state) do
      {:ok, cancellation} ->
        {_result, state} = stop_cancelled_worker(state, {:ok, cancellation})
        Lifecycle.finish_info(state)

      _ ->
        {:noreply, state}
    end
  end

  def watch_timeout(state, delay) do
    state = %{state | continuation_watch: nil}

    if watch_continuation?(state) do
      case external_cancellation(state) do
        {:ok, cancellation} ->
          Lifecycle.finish_info(Queue.drain(reconcile_abort(state, {:ok, cancellation})))

        _ ->
          {:noreply, watch(state, min(delay * 2, 5_000))}
      end
    else
      {:noreply, state}
    end
  end

  def watch(state, delay \\ 250) do
    if state.continuation_watch == nil and watch_continuation?(state) do
      %{
        state
        | continuation_watch: :erlang.start_timer(delay, self(), {:continuation_watch, delay})
      }
    else
      state
    end
  end

  defp watch_continuation?(state) do
    state.status == :blocked and state.current == nil and
      state.continuation_checkpoint == nil and state.continuation_reference != nil
  end

  defp abort_continuation(state) do
    # Order the cancellation and finish on the CAS before stopping the worker.
    # If finish won, the worker still carries the detailed result to publish.
    {result, state} = state |> track_abort() |> cancel_continuation()

    {result, state} =
      case {state.current, result} do
        {nil, _} ->
          {result, state |> reconcile_abort(result) |> watch() |> Queue.drain()}

        {_, {:error, :run_not_active}} ->
          {result, %{state | continuation_abort: nil}}

        _ ->
          stop_cancelled_worker(state, result)
      end

    reply = with {:ok, _} <- result, do: :ok

    if Lifecycle.superseded?(state),
      do: {:stop, {:shutdown, :superseded}, reply, state},
      else: {:reply, reply, state}
  end

  defp track_abort(%{current: nil} = state), do: state

  defp track_abort(%{current: current} = state),
    do: %{state | continuation_abort: Map.take(current, [:run_id, :request_id])}

  def stop_cancelled_worker(state, result) do
    current = state.current
    result = with :ok <- stop_worker(current), do: result

    {current, accounting} =
      case result do
        {:ok, %{record: record, evidence: {run_id, status, _}}} ->
          current = update_in(current.progress, &Map.delete(&1, :continuation_checkpoint))
          {current, cancellation_accounting(record, run_id, status)}

        _ ->
          {current, nil}
      end

    {:error, error} = outcome = Turn.failure(current, :cancelled, :cancelled, accounting)

    abort =
      Map.put(
        Map.take(current, [:run_id, :request_id]),
        :payload,
        EventStream.cancellation_error(error)
      )

    state = %{state | current: current, continuation_abort: abort}

    {result, Turn.finish(state, outcome, :no_event, :last_progress, &reconcile_abort(&1, result))}
  end

  def stop_worker(current) do
    _ = Task.Supervisor.terminate_child(ExAgent.TaskSupervisor, current.pid)

    if is_pid(current.writer) do
      ref = Process.monitor(current.writer)
      Process.exit(current.writer, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 ->
          Process.demonitor(ref, [:flush])
          {:error, :continuation_owner_not_quiescent}
      end
    else
      # No Store dispatch is allowed until the writer's registration ACK.
      :ok
    end
  end

  defp reconcile_abort(state, {:ok, %{record: nil}}) do
    %{
      state
      | status: :idle,
        continuation_reference: nil,
        continuation_request_id: nil,
        continuation_abort: nil,
        snapshot_fence: :absent
    }
  end

  defp reconcile_abort(state, {:ok, %{record: record, evidence: evidence}}) do
    state = publish_cancellation(state, record, evidence)
    ContinuationOps.state_from_record(%{state | continuation_abort: nil}, record)
  end

  defp reconcile_abort(state, {:error, _}), do: %{state | status: :blocked}

  defp abort_stored(
         %{continuation_reference: %{run_id: id}, continuation_checkpoint: token} = state,
         id
       )
       when not is_nil(token),
       do: {:reply, {:error, :checkpoint_pending}, state}

  defp abort_stored(%{status: :paused, continuation_reference: %{run_id: id} = ref} = state, id),
    do: abort_reference(state, ref)

  defp abort_stored(
         %{status: :blocked, continuation_reference: %{run_id: id} = observed} = state,
         id
       ) do
    lifetime = observed.record_id

    with {:ok, %{"record_id" => ^lifetime, "execution" => %{"run_id" => ^id}} = record} <-
           Store.load_record(state.store, :agent, state.agent_id) do
      abort_blocked_record(state, record, observed.attempt_id)
    else
      {:error, :not_found} -> {:reply, {:error, :run_not_active}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
      {:ok, _} -> {:reply, {:error, :continuation_abort_conflict}, state}
    end
  end

  defp abort_stored(state, _id), do: {:reply, {:error, :run_not_active}, state}

  defp abort_blocked_record(state, record, observed_attempt) do
    execution = record["execution"]
    ref = Record.runtime_reference(record, state.agent_id)

    cond do
      execution["state"] == "claimed" and ref.attempt_id == observed_attempt ->
        abort_reference(state, ref, %{"attempt_id" => ref.attempt_id})

      execution["state"] == "claimed" ->
        {:reply, {:error, :continuation_abort_conflict}, state}

      execution["state"] in ["ready", "pending"] or
          Record.recovered_model_uncertainty?(execution) ->
        abort_reference(state, ref)

      execution["state"] == "uncertain" ->
        # The cancelled turn can still need effect evidence.
        reply =
          if Record.closing(record) == "cancelled", do: :ok, else: {:error, :continuation_pending}

        {:reply, reply, state}

      true ->
        {result, state} = observed_cancellation(state, record)
        {:reply, {:error, :run_not_active}, Queue.drain(reconcile_abort(state, result))}
    end
  end

  defp abort_reference(state, ref, payload \\ %{}) do
    case abort_transition(
           state,
           ref.revision,
           ref.record_id,
           "cancel",
           Map.put(payload, "run_id", ref.run_id),
           :observed
         ) do
      {{:ok, _} = result, state} ->
        {:reply, :ok, state |> reconcile_abort(result) |> watch() |> Queue.drain()}

      {{:error, _} = error, %{continuation_checkpoint: nil} = state} ->
        {:reply, error, %{state | continuation_abort: nil}}

      {error, state} ->
        {:reply, error, reconcile_abort(state, error)}
    end
  end

  defp cancel_continuation(state, attempts \\ 3)
  defp cancel_continuation(state, 0), do: {{:error, :continuation_abort_conflict}, state}

  defp cancel_continuation(%{current: %{resume_reference: ref} = current} = state, attempts)
       when not is_nil(ref) do
    %{record_id: lifetime, run_id: run} = ref

    case Store.load_record(state.store, :agent, state.agent_id) do
      {:ok,
       %{
         "record_id" => ^lifetime,
         "revision" => revision,
         "execution" => %{"run_id" => ^run, "state" => status}
       } = record} ->
        state = observe_cancelled_admissions(state, record)

        if status in ~w(completed failed denied expired cancelled) or
             (status == "uncertain" and Record.closing(record) == "cancelled") do
          observed_cancellation(state, record)
        else
          payload =
            if status == "ready" and revision == ref.revision,
              do: %{"run_id" => run},
              else: %{"run_id" => run, "attempt_id" => current.attempt_id}

          abort_transition(state, revision, lifetime, "cancel", payload, attempts)
        end

      {:error, reason} = error when reason != :not_found ->
        {error, state}

      _ ->
        {{:error, :continuation_abort_conflict}, state}
    end
  end

  defp cancel_continuation(state, attempts) do
    case cancellation_record(state) do
      {:error, :not_found} ->
        if state.continuation_abort do
          case abort_execution(state) do
            {:ok, payload} ->
              abort_transition(
                state,
                :absent,
                generate_id("record_"),
                "create_cancelled",
                payload,
                attempts
              )

            {:error, _} = error ->
              {error, state}
          end
        else
          {{:ok, %{record: nil, evidence: nil}}, state}
        end

      {:error, _} = error ->
        {error, state}

      {:ok, record} ->
        state = observe_cancelled_admissions(state, record)

        abort =
          state.continuation_abort ||
            %{
              run_id: record["execution"]["run_id"],
              request_id: record["execution"]["request_id"]
            }

        state = %{state | continuation_abort: abort}
        target = abort.run_id
        same? = target == record["execution"]["run_id"]
        execution = record["execution"]
        status = execution["state"]

        cond do
          same? and
              (status in ~w(ready pending claimed) or
                 Record.recovered_model_uncertainty?(execution)) ->
            payload =
              case {state.current, status} do
                {%{attempt_id: attempt}, "claimed"} ->
                  %{"run_id" => target, "attempt_id" => attempt}

                {%{}, _} ->
                  %{"run_id" => target}

                {nil, _} ->
                  %{}
              end

            abort_transition(
              state,
              record["revision"],
              record["record_id"],
              "cancel",
              payload,
              attempts
            )

          same? ->
            observed_cancellation(state, record)

          status in ~w(completed failed denied expired cancelled) ->
            abort_transition(
              state,
              record["revision"],
              record["record_id"],
              "fence_admission",
              %{"run_id" => target},
              attempts
            )

          true ->
            {{:error, :continuation_abort_conflict}, state}
        end
    end
  end

  defp cancellation_record(state) do
    case Store.load_record(state.store, :agent, state.agent_id) do
      {:error, :legacy_snapshot} ->
        case Fork.confirm_seed(state.store, state.agent_id, state.snapshot_fence) do
          {:seed, _} -> {:error, :not_found}
          error -> error
        end

      result ->
        result
    end
  end

  defp abort_execution(state) do
    config = state.continuation_config
    %{run_id: run_id, request_id: request_id} = state.continuation_abort

    with {:ok, frame} <- ExAgent.Continuation.Frame.aborted(state.model, run_id, config) do
      execution = %{
        "continuation_id" => generate_id("continuation_"),
        "run_id" => run_id,
        "request_id" => request_id,
        "definition" => config.definition,
        "policy" => config.policy,
        "model_ref" => config.model_ref,
        "deadline_at" => config[:deadline_at],
        "expires_at" => config.expires_at,
        "progress" => %{"runtime" => frame}
      }

      payload =
        %{
          "execution" => execution,
          "snapshot" => ExAgent.Continuation.Record.snapshot_data(Persistence.snapshot(state))
        }

      {:ok, Fork.seed_payload(payload, state.snapshot_fence)}
    end
  rescue
    _ -> {:error, :invalid_continuation_snapshot}
  end

  defp abort_transition(state, revision, lifetime, operation, payload, attempts) do
    command = %{
      "record_id" => lifetime,
      "operation" => operation,
      "operation_id" => generate_id("abort_"),
      "actor_id" => "exagent-server",
      "payload" => payload
    }

    token =
      Checkpoint.token(
        state.continuation_config.store.namespace,
        state.agent_id,
        revision,
        command
      )

    limit =
      Map.get(
        state.continuation_config,
        :max_checkpoint_bytes,
        ExAgent.Continuation.Record.max_bytes()
      )

    with :ok <- ExAgent.Retention.check(token, limit, :checkpoint) do
      case ExAgent.Continuation.retry_checkpoint(state.store, token) do
        {:ok, %{record: record, receipt: receipt}} ->
          {{:ok, %{record: record, evidence: cancellation_receipt(token, receipt)}}, state}

        {:error, reason}
        when attempts == :observed and reason in [:conflict, :record_mismatch, :not_found] ->
          {{:error, :continuation_abort_conflict}, state}

        {:error, :invalid_transition}
        when operation == "cancel" and is_map_key(payload, "run_id") ->
          {{:error, :continuation_abort_conflict}, state}

        {:error, reason} when reason in [:conflict, :record_mismatch] ->
          cancel_continuation(state, attempts - 1)

        {:error, reason} ->
          error = Persistence.checkpoint_error(token, reason)

          {{:error, error},
           %{state | continuation_checkpoint: token, continuation_checkpoint_error: error}}
      end
    else
      {:error, _} = error -> {error, state}
    end
  end

  # A retry may return a newer record. Use the exact cancellation or admission
  # fence receipt for the event's status and revision.
  def cancellation_receipt(
        %{"command" => %{"actor_id" => "exagent-server", "operation" => operation}},
        %{
          "operation" => operation,
          "run_id" => run_id,
          "revision" => revision,
          "state" => status
        }
      )
      when operation in ["cancel", "create_cancelled"] and status in ["cancelled", "uncertain"],
      do: {run_id, status, revision}

  def cancellation_receipt(
        %{"command" => %{"operation" => "fence_admission", "payload" => %{"run_id" => run_id}}},
        %{"operation" => "fence_admission", "revision" => revision}
      ),
      do: {run_id, "cancelled", revision}

  def cancellation_receipt(_, _), do: nil

  defp observed_cancellation(
         %{current: %{run_id: run_id}} = state,
         %{"execution" => %{"run_id" => run_id, "state" => status}} = record
       )
       when status in ["cancelled", "uncertain"] do
    evidence =
      external_cancellation_evidence(state, record) ||
        if(status == "uncertain", do: {run_id, status, record["revision"]})

    if evidence,
      do: {{:ok, %{record: record, evidence: evidence}}, state},
      else: {{:error, :run_not_active}, state}
  end

  defp observed_cancellation(%{current: %{}} = state, _record),
    do: {{:error, :run_not_active}, state}

  defp observed_cancellation(state, record),
    do: {{:ok, %{record: record, evidence: external_cancellation_evidence(state, record)}}, state}

  def external_cancellation(state) do
    with {:ok, record} <- Store.load_record(state.store, :agent, state.agent_id),
         {_, _, _} = evidence <- external_cancellation_evidence(state, record) do
      {:ok, %{record: record, evidence: evidence}}
    else
      _ -> :unchanged
    end
  end

  defp external_cancellation_evidence(
         %{current: %{run_id: run_id, resume_reference: resume, attempt_id: attempt}},
         %{"execution" => %{"run_id" => run_id}} = record
       ) do
    if is_nil(resume) or
         (resume.record_id == record["record_id"] and
            own_or_unclaimed_resume?(record, resume, attempt)),
       do: Record.cancellation_evidence(record)
  end

  defp external_cancellation_evidence(
         %{
           status: :blocked,
           continuation_reference: %{record_id: id, run_id: run, revision: seen}
         },
         %{"record_id" => id, "execution" => %{"run_id" => run, "state" => "cancelled"}} = record
       ) do
    case Record.cancellation_evidence(record) do
      {^run, _, revision} = evidence when revision > seen -> evidence
      _ -> nil
    end
  end

  defp external_cancellation_evidence(_, _), do: nil

  defp own_or_unclaimed_resume?(record, resume, attempt) do
    claims =
      for {_, %{"operation" => "claim", "run_id" => run, "revision" => revision} = receipt} <-
            record["receipts"],
          run == resume.run_id and revision > resume.revision,
          do: receipt

    case Enum.max_by(claims, & &1["revision"], fn -> nil end) do
      nil -> true
      %{"attempt_id" => ^attempt} -> true
      _ -> false
    end
  end

  def publish_cancellation(state, _record, nil), do: state

  def publish_cancellation(state, record, {run_id, status, revision}) do
    {request_id, previous} =
      case state.continuation_abort do
        %{run_id: ^run_id, request_id: id} = abort -> {id, abort[:payload]}
        _ -> {record["execution"]["request_id"], nil}
      end

    payload =
      case cancellation_accounting(record, run_id, status) do
        nil ->
          previous

        accounting ->
          partial = Map.merge(accounting, %{run_id: run_id, root_run_id: run_id})

          payload =
            EventStream.cancellation_error(%RunError{reason: :cancelled, partial: partial})

          case previous do
            %{partial: old} ->
              %{
                previous
                | partial: Map.merge(old, Map.take(payload.partial, Map.keys(accounting)))
              }

            nil ->
              payload
          end
      end

    broadcast_c7_cancellation(
      state,
      %{run_id: run_id, request_id: request_id},
      status,
      revision,
      payload
    )
  end

  # The validated scope includes the admissions committed with model intents.
  # Progress sent by the worker can lag an in-flight request.
  defp observe_cancelled_admissions(%{current: nil} = state, _record), do: state

  defp observe_cancelled_admissions(%{current: current} = state, record) do
    frame = cancellation_frame(record, current.run_id)
    counts = ScopeLedger.counts(frame["scope"], current.run_id) || %{}
    update_in(state.current.progress, &Map.merge(&1, counts))
  end

  defp cancellation_accounting(record, run_id, status) do
    frame = cancellation_frame(record, run_id)

    with %{usage: usage} = accounting <- ScopeLedger.accounting(frame["scope"], run_id) do
      accounting =
        if status == "uncertain",
          do: Map.merge(accounting, UsageCoverage.incomplete(usage)),
          else: accounting

      Map.merge(accounting, %{
        run_step: frame["run_step"],
        model_request_id: frame["model_request_id"]
      })
    end
  end

  defp cancellation_frame(%{"execution" => %{"run_id" => run_id} = execution}, run_id),
    do: get_in(execution, ["progress", "runtime"])

  defp cancellation_frame(_, _), do: nil

  defp broadcast_c7_cancellation(state, request, status, revision, payload) do
    EventStream.broadcast_cancellation(
      state,
      request,
      ExAgent.Continuation.stored_status(status),
      ExAgent.ServerPersistence.atomic(revision, nil),
      payload || Event.error_payload(:cancelled)
    )
  end
end
