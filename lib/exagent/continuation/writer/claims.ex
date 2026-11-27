defmodule ExAgent.Continuation.Writer.Claims do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Retention, Store}
  alias ExAgent.Continuation.{Budget, Checkpoint, Frame, Lease, Record, Transition, Writer}

  alias ExAgent.Continuation.Writer.{Checkpoints, Config, FollowUps, Owner}
  alias ExAgent.Message.Usage

  @max_renewal_timer_ms 86_400_000

  def open(run, %{kind: :composition} = config, record, nil) do
    with {:ok, config} <- Config.config(config),
         {:ok, frame} <- Frame.capture_structural(run, config),
         :ok <- structural_binding(record, frame, config),
         command = structural_create(run, frame, config),
         {:ok, %{record: projected}} <-
           Transition.apply(
             nil,
             {config.store.namespace, :agent, config.id},
             :absent,
             command,
             structural_preview_time(command["payload"]["execution"])
           ),
         :ok <- structural_claim_capacity(record || projected, config),
         true <-
           Retention.bytes(Checkpoints.token(config, :absent, command)) <=
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()),
         {:ok, checkpoint} <- Checkpoint.new(config.store, :agent, config.id, config.durability),
         :ok <- ExecutionScope.mark_durable(run.execution_scope),
         {:ok, pid} <- GenServer.start_link(Writer, {self(), config, checkpoint}) do
      case register_owner(pid, config) do
        :ok ->
          case Owner.call(pid, {:open_structural, run, command, record}) do
            {:ok, data} -> {:ok, pid, data}
            {:error, reason} -> {:ok, pid, {:error, reason}}
          end

        error ->
          Writer.stop(pid)
          error
      end
    else
      false -> {:error, :continuation_frame_limit}
      error -> error
    end
  end

  def open(_, _, %{"record_version" => 2}, _), do: {:error, :structural_root_requires_definition}

  def open(_, %{kind: _}, _, _), do: {:error, :invalid_continuation_configuration}

  def open(state, config, record, reference) do
    with {:ok, frame} <-
           Frame.capture(
             state,
             config,
             "request",
             if(state.continuation_frame,
               do: Map.get(state.continuation_frame, "children", %{}),
               else: %{}
             )
           ),
         {:ok, checkpoint} <- Checkpoint.new(config.store, :agent, config.id, config.durability),
         :ok <- ExecutionScope.mark_durable(state.execution_scope),
         {:ok, pid} <- GenServer.start_link(Writer, {self(), config, checkpoint}) do
      case register_owner(pid, config) do
        :ok ->
          case GenServer.call(pid, open_request(state, frame, record, reference), :infinity) do
            {:ok, attempt_id} -> {:ok, pid, attempt_id}
            {:error, reason} -> {:ok, pid, {:error, reason}}
          end

        {:error, _} = error ->
          Writer.stop(pid)
          error
      end
    end
  end

  defp open_request(state, frame, nil, nil), do: {:open, state, frame}

  defp open_request(state, _frame, record, reference),
    do:
      {:open_resume, state.execution_scope, state.continuation_nodes, record, reference,
       FollowUps.job_notice_turn?(state)}

  defp structural_binding(nil, _, config) do
    case Store.load_record(config.store, :agent, config.id) do
      {:error, :not_found} -> :ok
      {:ok, _} -> {:error, :continuation_pending}
      error -> error
    end
  end

  defp structural_binding(record, frame, config) do
    with :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         true <- record["record_version"] === 2,
         true <- record["execution"]["progress"]["runtime"] === frame,
         true <- record["execution"]["policy"] === config.policy do
      :ok
    else
      _ -> {:error, :structural_root_changed}
    end
  end

  defp structural_create(run, frame, config) do
    execution = %{
      "kind" => "composition",
      "continuation_id" => id("continuation"),
      "run_id" => run.run_id,
      "definition" => config.definition,
      "policy" => config.policy,
      "deadline_at" => config[:deadline_at],
      "expires_at" => config.expires_at,
      "progress" => %{
        "runtime" => frame,
        "active_budget" => Budget.new(config[:active_time_limit_ms])
      }
    }

    Checkpoint.runtime_command(id("record"), "create", %{
      "snapshot" => ExAgent.Continuation.StructuralSnapshot.new(config.id, frame),
      "execution" => execution
    })
  end

  # Preview the shape before writing. The actual create and claim recheck
  # expiry inside the Store, whose UTC clock may differ from this process's.
  defp structural_preview_time(execution) do
    now = System.system_time(:millisecond)
    limit = Lease.limit(execution)
    if limit, do: max(0, min(now, limit - 1)), else: now
  end

  defp claim_payload(config, attempt_id) do
    %{
      "owner_id" => id("owner"),
      "attempt_id" => attempt_id,
      "lease_ms" => config.lease_ms,
      "deadline_at" => config[:deadline_at],
      "expires_at" => config[:expires_at],
      "active_limit_ms" => config[:active_time_limit_ms]
    }
  end

  # Check the claimed record as well as create: its receipt and cleanup horizon
  # grow before any leaf exists. IDs have the same fixed encoded width as claim/1.
  defp structural_claim_capacity(record, config) do
    payload = claim_payload(config, id("attempt"))
    claim = Checkpoint.runtime_command(record["record_id"], "claim", payload)

    case Transition.apply(
           record,
           {config.store.namespace, :agent, config.id},
           record["revision"],
           claim,
           record["updated_at"]
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp register_owner(pid, config) do
    case config[:on_writer] do
      nil ->
        :ok

      callback when is_function(callback, 1) ->
        if callback.(pid) == :ok, do: :ok, else: {:error, :continuation_owner_registration_failed}

      _ ->
        {:error, :continuation_owner_registration_failed}
    end
  rescue
    _ -> {:error, :continuation_owner_registration_failed}
  catch
    _, _ -> {:error, :continuation_owner_registration_failed}
  end

  def claim_composition(record, config) do
    with :ok <- structural_claim_capacity(record, config),
         {:ok, checkpoint} <- Checkpoint.new(config.store, :agent, config.id, config.durability),
         {:ok, pid} <- GenServer.start_link(Writer, {self(), config, checkpoint}) do
      case Owner.call(pid, {:claim_composition, record}) do
        {:ok, claimed} ->
          {:ok, pid, claimed}

        error ->
          token =
            case Writer.pending(pid) do
              %{token: token} -> token
              _ -> nil
            end

          Writer.stop(pid)
          {:error, {:composition_claim_failed, error, token}}
      end
    end
  end

  def claim_record(s, record) do
    {reply, next} = claim(%{s | record: record})
    {:reply, reply, next}
  end

  def attempt_deadline(s) do
    reply = with :ok <- Lease.check(s.lease), do: {:ok, s.attempt_deadline}
    {:reply, reply, s}
  end

  def lease_status(%{record: %{"execution" => %{"state" => "cancelled"}}} = s),
    do: {:reply, {:error, :cancelled}, s}

  def lease_status(s), do: {:reply, Lease.check(s.lease), s}

  def bind_composition_scope(s, root, owner) do
    with true <- owner == s.owner,
         nil <- s.scope,
         "claimed" <- s.record["execution"]["state"],
         true <- root.run_id == s.record["execution"]["run_id"],
         :ok <- Lease.check(s.lease),
         :ok <- register_owner(self(), s.config),
         :ok <- ExecutionScope.bind_continuation_lease(root, s.lease) do
      {:reply, :ok, %{s | scope: root}}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_composition_restore}, s}
    end
  end

  def open_structural(s, run, command, record) do
    s = %{s | scope: run.execution_scope}

    {reply, s} =
      if is_nil(record) do
        Checkpoints.write_command(s, :absent, command)
      else
        {{:ok, record}, %{s | record: record}}
      end

    {reply, s} = if match?({:ok, _}, reply), do: claim(s), else: {reply, s}
    {:reply, reply, s}
  end

  def open_run(s, run, frame) do
    progress = %{
      "runtime" => frame,
      "active_budget" => Budget.new(s.config[:active_time_limit_ms])
    }

    execution = %{
      "continuation_id" => id("continuation"),
      "run_id" => run.run_id,
      "request_id" => s.config[:request_id] || run.run_id,
      "definition" => s.config.definition,
      "policy" => s.config.policy,
      "model_ref" => s.config.model_ref,
      "deadline_at" => s.config[:deadline_at],
      "expires_at" => s.config.expires_at,
      "progress" => progress
    }

    s = %{
      s
      | scope: run.execution_scope,
        nodes: run.continuation_nodes,
        job_notice_turn?: FollowUps.job_notice_turn?(run)
    }

    {reply, s} =
      case fenced_record(s.config) do
        {:error, :not_found} ->
          create_root(s, run, execution, nil)

        {:seed, seed} ->
          create_root(s, run, execution, seed)

        {:ok, %{"execution" => %{"state" => state}} = record}
        when state in ~w(completed failed denied expired cancelled) ->
          s = %{s | record: record}
          Checkpoints.write(s, "start", start_payload(s, run, execution))

        {:ok, _} ->
          {{:error, :continuation_pending}, s}

        {:error, reason} ->
          {{:error, reason}, s}
      end

    {reply, s} = if match?({:ok, _}, reply), do: claim(s), else: {reply, s}
    {reply, s} = admission_conflict(reply, s)
    {:reply, open_attempt(reply), s}
  end

  def open_resume(s, scope, nodes, record, reference, job_notice_turn?) do
    {reply, s} =
      case Config.check_fence(s.config, record) do
        :ok ->
          claim(
            %{s | record: record, scope: scope, nodes: nodes, job_notice_turn?: job_notice_turn?},
            reference
          )

        error ->
          {error, s}
      end

    {reply, s} = admission_conflict(reply, s)

    {:reply, open_attempt(reply), s}
  end

  defp execution_progress(execution, config, revision) do
    progress = execution["progress"] |> Map.put("snapshot_revision_base", revision)

    progress =
      if config[:snapshot_base_usage],
        do: Map.put(progress, "conversation_usage", Usage.to_map(config.snapshot_base_usage)),
        else: progress

    %{execution | "progress" => progress}
  end

  defp start_payload(s, run, execution) do
    revision = s.record["snapshot"]["revision"]

    if ExAgent.Store.FollowUps.initial_operation?(run.run_id, "start") do
      previous = s.record["snapshot"]
      snapshot = Checkpoints.capture_snapshot(run, %{s | record: nil}, nil, previous)

      %{
        "execution" => execution_progress(execution, s.config, revision + 1),
        "snapshot" => Map.put(snapshot, "revision", revision + 1)
      }
    else
      %{"execution" => execution_progress(execution, s.config, revision)}
    end
  end

  defp claim(s, reference \\ nil) do
    payload = claim_payload(s.config, s.config[:attempt_id] || id("attempt"))
    sent_at = System.monotonic_time(:millisecond)
    {reply, s} = write_claim(s, reference, payload)

    case reply do
      {:ok, %{replayed: false} = grant} ->
        started_at = System.monotonic_time(:millisecond)
        lease = Lease.live(s.record, grant, sent_at)

        s = %{
          s
          | started_at: started_at,
            lease: lease,
            nodes:
              Map.new(s.nodes, fn {key, node} ->
                {key,
                 update_in(
                   node.state.execution_scope,
                   &ExecutionScope.limit_deadline(&1, lease.deadline)
                 )}
              end),
            attempt_deadline:
              ExAgent.Continuation.CompositionRestore.attempt_deadline(
                s.record,
                started_at,
                lease.deadline
              )
        }

        reply =
          with :ok <- bind_scope_lease(s.scope, lease), do: {:ok, s.record}

        if match?({:ok, _}, reply) and Lease.check(lease) == :ok do
          schedule_renewal(s, initial_renewal_advance(s))
        end

        {reply, s}

      {:ok, _} ->
        {{:error, :stale_receipt}, s}

      {:error, {:continuation_checkpoint_failed, :expired}} ->
        # The Store rejected the claim before commit. Preserve the runtime
        # deadline error for agents, including retries after authorization.
        checkpoint = %{s.checkpoint | pending: nil, error: nil}
        reason = if s.record["record_version"] == 1, do: :deadline_exceeded, else: :expired
        {{:error, reason}, %{s | checkpoint: checkpoint}}

      error ->
        {error, s}
    end
  end

  defp write_claim(s, nil, payload), do: Checkpoints.write(s, "claim", payload)

  defp write_claim(s, reference, payload) do
    Checkpoints.write(
      s,
      reference.revision,
      "claim",
      Map.put(payload, "run_id", reference.run_id),
      reference.record_id
    )
  end

  # Structural restore binds its scope separately and reports the confirmed
  # revision even when the local window elapsed before it received the ACK.
  defp bind_scope_lease(nil, _), do: :ok

  defp bind_scope_lease(scope, lease) do
    with :ok <- Lease.check(lease), do: ExecutionScope.bind_continuation_lease(scope, lease)
  end

  # Spread claims granted together without spending the retry margin or
  # increasing the steady rate of renewals.
  defp initial_renewal_advance(s) do
    spread = min(div(s.config.lease_ms, 8), @max_renewal_timer_ms)
    identity = {s.record["record_id"], s.record["execution"]["attempt_id"]}
    if spread > 0, do: :erlang.phash2(identity, spread) + 1, else: 0
  end

  defp schedule_renewal(s, advance_ms) do
    execution = s.record["execution"]
    limit = Lease.limit(execution)

    if is_nil(limit) or execution["lease_until"] < limit do
      delay = renewal_delay(s, advance_ms) |> max(1) |> min(@max_renewal_timer_ms)
      Process.send_after(self(), {:renew_lease, advance_ms}, delay)
    end
  end

  defp renewal_delay(s, advance_ms) do
    Lease.remaining(s.lease) - max(div(s.config.lease_ms, 2), 1) - advance_ms
  end

  defp retry_renewal(s, advance_ms) do
    remaining = Lease.remaining(s.lease)
    delay = s.config.lease_ms |> div(8) |> max(10) |> min(250)

    if remaining > 1,
      do: Process.send_after(self(), {:renew_lease, advance_ms}, min(delay, remaining - 1))
  end

  def renew_lease(
        %{
          record: %{"execution" => %{"state" => "claimed"}},
          checkpoint: %{pending: nil},
          lease: %Lease{limit: limit} = lease
        } = s,
        advance_ms
      ) do
    cond do
      not Process.alive?(s.owner) or Lease.check(lease) != :ok ->
        s

      renewal_delay(s, advance_ms) > 0 ->
        schedule_renewal(s, advance_ms)
        s

      true ->
        command = Lease.command(s.record, s.config.lease_ms)
        sent_at = System.monotonic_time(:millisecond)

        case Store.transition(s.config.store, :agent, s.config.id, s.record["revision"], command) do
          {:ok, %{lease_until: until_ms} = grant} when is_nil(limit) or until_ms <= limit ->
            Lease.refresh(lease, grant, sent_at)
            s = %{s | record: Lease.put_until(s.record, until_ms)}
            schedule_renewal(s, 0)
            s

          {:error, reason} when reason in [:unavailable, :lease_not_extended] ->
            # The adapter confirmed this renewal did not commit. The old
            # horizon is still the only one that authorizes work.
            retry_renewal(s, advance_ms)
            s

          result ->
            reason =
              case result do
                {:error, reason} -> reason
                _ -> :invalid_store_return
              end

            Lease.lose(lease, reason)

            if reason == :stale_owner and s.config[:on_stale_lease],
              do: s.config.on_stale_lease.()

            if reason in [:stale_owner, :conflict],
              do: Checkpoints.observe_cancellation(s),
              else: s
        end
    end
  end

  def renew_lease(s, _advance_ms), do: s

  defp create_root(s, run, execution, seed) do
    execution = execution_progress(execution, s.config, if(seed, do: seed.revision, else: 0))

    snapshot =
      if seed do
        # The root has not dispatched yet. Keep the reviewed prefix rows
        # alongside the new input, before any model request is committed.
        data = Record.snapshot_data(seed)
        snapshot = Checkpoints.capture_snapshot(run, s, nil, data)
        Map.put(snapshot, "revision", seed.revision)
      else
        Checkpoints.snapshot(run, s)
      end

    payload =
      %{"snapshot" => snapshot, "execution" => execution}
      |> ExAgent.Server.Fork.seed_payload(s.config[:snapshot_fence])

    Checkpoints.write(s, :absent, "create", payload, id("record"))
  end

  defp id(prefix),
    do: prefix <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp fenced_record(config) do
    result = Store.load_record(config.store, :agent, config.id)

    case result do
      {:ok, record} ->
        with :ok <- Config.check_fence(config, record), do: result

      {:error, :not_found} ->
        with :ok <- Config.check_fence(config, nil), do: result

      {:error, :legacy_snapshot} ->
        ExAgent.Server.Fork.confirm_seed(config.store, config.id, config[:snapshot_fence])

      error ->
        error
    end
  end

  defp admission_conflict(
         {:error, {:continuation_checkpoint_failed, reason}},
         %{config: %{snapshot_fence: _}} = s
       )
       when reason in [:conflict, :record_mismatch, :not_found], do: {{:error, :superseded}, s}

  defp admission_conflict(reply, s), do: {reply, s}

  # The run needs the attempt identity. The writer owns the confirmed journal.
  defp open_attempt({:ok, %{"execution" => %{"attempt_id" => id}}}), do: {:ok, id}

  defp open_attempt({:error, _} = error), do: error
end
