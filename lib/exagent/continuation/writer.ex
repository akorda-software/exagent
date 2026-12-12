defmodule ExAgent.Continuation.Writer do
  @moduledoc false
  use GenServer
  alias ExAgent.{ExecutionScope, Message}
  alias ExAgent.Continuation.{Frame, HandoffJournal, Lease}
  alias ExAgent.Observability.OpenTelemetry

  alias ExAgent.Continuation.Writer.{
    Checkpoints,
    Claims,
    Config,
    Delegation,
    Effects,
    FollowUps,
    Owner,
    Settlement,
    Structural,
    Workflow
  }

  def config(config), do: Config.config(config)

  @doc false
  def agent_runtime_config(config), do: Config.agent_runtime_config(config)

  @doc false
  def runtime_keys, do: Config.runtime_keys()

  def snapshot_fence(record), do: Config.snapshot_fence(record)

  def check_fence(config, record), do: Config.check_fence(config, record)

  def close(pid, %{on_snapshot_fence: notify}) when is_pid(pid) and is_function(notify, 2) do
    case Owner.call(pid, :confirmed_snapshot) do
      {%{record_id: _} = fence, projection} -> notify.(fence, projection)
      _ -> :ok
    end

    stop(pid)
  end

  def close(pid, _), do: stop(pid)

  def bind_run_options(opts), do: Config.bind_run_options(opts)

  def deadline(opts), do: Config.deadline(opts)

  def open(state, config, record \\ nil, reference \\ nil),
    do: Claims.open(state, config, record, reference)

  def stop(nil), do: :ok

  def stop(pid) do
    if Process.alive?(pid) do
      Owner.call(pid, :release_interrupted_tool)
      GenServer.stop(pid)
    end
  catch
    :exit, _ -> :ok
  end

  def model_begin(nil, _), do: :ok
  def model_begin(pid, state), do: Owner.call(pid, {:model_begin, state})

  @doc false
  def check_request_projection(%{continuation_version: version} = run) when version in [10, 11],
    do: ExAgent.Continuation.PlanProjection.check_live(run)

  def check_request_projection(_), do: :ok

  def model_done(nil, _), do: :ok

  def model_done(pid, run) do
    with {:ok, response_json} <- Message.checkpoint_response_json(List.last(run.messages)),
         do: Owner.call(pid, {:model_done, run, response_json})
  end

  def model_retry(nil, _, _), do: :ok

  def model_retry(pid, run, response) do
    with {:ok, response_json} <- Message.checkpoint_response_json(response),
         do: Owner.call(pid, {:model_retry, run, response_json, response})
  end

  def output_resolution(nil, _, _, _, _), do: :ok

  def output_resolution(pid, run, decision, parts, output),
    do: Owner.call(pid, {:output_resolution, run, decision, parts, output})

  def reject_output(run, output_call, parts, reason),
    do: Owner.call(run.continuation, {:reject_output, run, output_call, parts, reason})

  def batch(nil, _), do: :ok
  def batch(pid, state), do: Owner.call(pid, {:batch, state})
  def saved(nil, _, _), do: nil
  def saved(pid, run_id, id), do: Owner.call(pid, {:saved, run_id, id})

  def admit(pid, state, call, tool),
    do: Effects.admit_tool(pid, state, call, tool, nil, nil)

  # Second admission of an edited call, with the reviewer's arguments revalidated.
  def admit_edited(pid, state, call, tool, args),
    do: Effects.admit_tool(pid, state, call, tool, args, nil)

  def admit_checked(pid, state, call, tool, edited, certificate),
    do: Effects.admit_tool(pid, state, call, tool, edited, certificate)

  def tool_output_checked(pid, run, id, certificate),
    do: Owner.call(pid, {:tool_output_checked, run, id, certificate})

  def outcome(nil, _, _), do: :ok
  def outcome(pid, state, part), do: Owner.call(pid, {:outcome, state, part})
  def pause(pid, state, parts), do: Owner.call(pid, {:pause, state, parts})
  def finish(nil, _, _), do: :ok
  # Encoding may invoke application protocols. Keep it in the run process.
  def finish(pid, %{job_result: true, parent_run_id: nil} = state, output),
    do: Owner.call(pid, {:finish, state, ExAgent.Jobs.result_text(output, 65_536)})

  def finish(pid, state, output), do: Owner.call(pid, {:finish, state, output})

  def guardrail_failed(pid, run, verdict), do: Owner.call(pid, {:guardrail_failed, run, verdict})

  def fail_turn(_, reason) when reason in [:cancelled, :superseded, :follow_up_not_pending],
    do: :ok

  def fail_turn(_, {:continuation_checkpoint_failed, _}), do: :ok

  def fail_turn(
        %{continuation: pid, parent_run_id: nil, continuation_version: version} = run,
        {:tool_execution_failed, _, _}
      )
      when is_pid(pid) and version not in [10, 11],
      do: Owner.call(pid, {:fail_turn, run})

  def fail_turn(
        %{
          continuation: pid,
          settle_failed_turn?: true,
          parent_run_id: nil
        } = run,
        reason
      )
      when is_pid(pid),
      do: if(Lease.failure?(reason), do: :ok, else: Owner.call(pid, {:fail_turn, run}))

  def fail_turn(_, _), do: :ok
  def failed(pid), do: Owner.call(pid, :failed)

  def interrupted_tool(pid, run, call_id),
    do: Owner.call(pid, {:interrupted_tool, run.run_id, run.model_request_id, call_id})

  # Only call from a request gate that refused before begin_effect.
  def reject_request(%{continuation: pid} = run, reason)
      when is_pid(pid) and run.continuation_version in [10, 11],
      do: Owner.call(pid, {:reject_request, run.attempt_id, run.run_id, reason})

  def reject_request(%{job_result: true, continuation: pid, parent_run_id: nil} = run, reason)
      when is_pid(pid),
      do: FollowUps.reject_request(pid, run, reason)

  def reject_request(_, _), do: :ok

  def child(pid, run, call), do: Owner.call(pid, {:child, run, call})

  def attach(pid, parent, run, call, config, options),
    do: Owner.call(pid, {:attach, parent, run, call, config, options})

  def observed_outcome(nil, run, part, input) do
    ExecutionScope.contribute(
      run.execution_scope,
      {run.model_request_id, part.tool_call_id},
      input
    )

    :ok
  end

  def observed_outcome(pid, run, part, input),
    do: Owner.call(pid, {:observed_outcome, run, part, input})

  # The retry budget per tool name of the current batch. Frame10/11 read the
  # persisted batch: a batch opened by 2.x keeps a zero budget for an unoffered
  # name.
  def limits(pid, %{continuation_version: version} = state)
      when not is_nil(pid) and version in [10, 11] do
    case Owner.call(pid, {:limits10, state}) do
      %{} = limits -> limits
      _ -> ExAgent.Continuation.ToolEvidence.batch(state)["limits"]
    end
  end

  def limits(_pid, state), do: ExAgent.Continuation.ToolEvidence.batch(state)["limits"]

  def tool_resolution(nil, _, _, _, _, _), do: :ok

  def tool_resolution(pid, run, parts, controls, settle_error, failure),
    do: Owner.call(pid, {:tool_resolution, run, parts, controls, settle_error, failure})

  def settle(nil, _, parts, _), do: {parts, nil}

  def settle(pid, state, parts, controls) do
    case Owner.call(pid, {:settle, state, parts, controls}) do
      {:ok, retained} -> {retained, nil}
      {:settled, retained, reason} -> {retained, reason}
      {:error, reason} -> {parts, reason}
    end
  end

  def handoff_args(pid, run, call, target),
    do: Owner.call(pid, {:handoff_args, run, call, target})

  def handoff(pid, next, target, call, input),
    do: Owner.call(pid, {:handoff, next, target, call, input})

  def reference(pid), do: Owner.call(pid, :reference)
  def confirmed_record(pid), do: Owner.call(pid, :confirmed_record)
  def pending(pid), do: Owner.call(pid, :pending)

  def record_metadata(record, config, token \\ nil),
    do: Checkpoints.record_metadata(record, config, token)

  def claim_composition(record, config), do: Claims.claim_composition(record, config)

  def bind_composition_scope(pid, root), do: Owner.call(pid, {:bind_composition_scope, root})

  # The structural attempt's span is owned by the workflow, outside its leaves.
  def observe_attempt(pid, operation) do
    if ids = OpenTelemetry.pause_trace(operation), do: Owner.call(pid, {:observe_attempt, ids})
    :ok
  end

  def attempt_deadline(pid), do: Owner.call(pid, :attempt_deadline)
  def check_lease(pid), do: Owner.call(pid, :lease_status)

  def failure_reason(_, :cancelled), do: :cancelled

  def failure_reason(pid, reason) when is_pid(pid) do
    case {Owner.call(pid, :failure_status), reason} do
      {{:error, :cancelled}, _} ->
        :cancelled

      {_, {:continuation_checkpoint_failed, _}} ->
        reason

      {{:error, lease_error}, _} ->
        if Lease.failure?(lease_error), do: lease_error, else: reason

      {:ok, _} ->
        reason
    end
  end

  def failure_reason(_, reason), do: reason

  def step_status(record, config, step_id), do: Workflow.step_status(record, config, step_id)

  def step_descriptor(pid, definition, step_id, deadline),
    do: Owner.call(pid, {:step_descriptor, definition, step_id, deadline})

  def attach_step(pid, ticket, run, options),
    do: Owner.call(pid, {:attach_step, ticket, run, options})

  def release_step(pid, ticket), do: Owner.call(pid, {:release_step, ticket})

  def delegate_definitions(pid, catalog), do: Owner.call(pid, {:delegate_definitions, catalog})

  def delegate_definition(pid, descriptor),
    do: Owner.call(pid, {:delegate_definition, descriptor})

  def call10(pid, run, id), do: Owner.call(pid, {:call10, run, id})

  def phase10(pid, run, id, operation, data \\ %{}),
    do: Owner.call(pid, {:phase10, run, id, operation, data})

  def consume10(pid, run, operation), do: Owner.call(pid, {:consume10, run, operation})

  def worker_begin(pid, run, role, call_id \\ nil),
    do: Owner.call(pid, {:worker_begin, run, role, call_id})

  def worker_done(pid, identity), do: Owner.call(pid, {:worker_done, identity})
  def drain_node(pid, run_id), do: Owner.call(pid, {:drain_node, run_id})

  def restore_nodes10(pid, root, nodes), do: Owner.call(pid, {:restore_nodes10, root, nodes})

  def flow_checkpoint(pid, operation, data),
    do: Owner.call(pid, {:flow_checkpoint, operation, data})

  def flow_callback(pid, operation, callback),
    do: Owner.call(pid, {:flow_callback, operation, callback})

  def follow_up_owner(pid) when is_pid(pid), do: Owner.call(pid, :follow_up_owner)
  def follow_up_owner(_), do: {:error, :follow_up_requires_conversation}

  def flow_branch_done(pid, id) do
    with :ok <- drain_node(pid, "branch:" <> id), do: Owner.call(pid, {:flow_branch_done, id})
  end

  @impl true
  def init({owner, config, checkpoint}) do
    {:ok,
     %{
       owner: owner,
       monitor: Process.monitor(owner),
       config: config,
       checkpoint: checkpoint,
       record: nil,
       job_notice_turn?: false,
       pending: %{},
       guardrail_checks: %{},
       scope: nil,
       pause_trace: nil,
       nodes: %{},
       delegate_definitions: [],
       workers: %{},
       interrupted_tool: nil,
       drain_waiters: [],
       workflow_callback: nil,
       step_ticket: nil,
       flow_tickets: %{},
       lease: nil,
       attempt_deadline: nil,
       started_at: System.monotonic_time(:millisecond)
     }}
  end

  @impl true
  def format_status(status) do
    # Runtime messages/config contain trusted model handles, deps and callbacks;
    # crash reporting must not dump them or whole persisted application payloads.
    ExAgent.Runtime.format_status(status, :continuation_writer)
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = s), do: {:stop, :normal, s}

  def handle_info({:renew_lease, advance_ms}, s),
    do: {:noreply, s |> Claims.renew_lease(advance_ms) |> Workflow.check_callback()}

  def handle_info({ref, result}, %{workflow_callback: %{task: %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, Workflow.finish_callback(s, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{workflow_callback: %{task: %{ref: ref}}} = s),
    do: {:noreply, Workflow.finish_callback(s, :worker_exit)}

  def handle_info(
        {:timeout, timer, :workflow_callback},
        %{workflow_callback: %{timer: timer}} = s
      ),
      do: {:noreply, Workflow.check_callback(put_in(s.workflow_callback.timer, nil))}

  def handle_info({:timeout, _stale, :workflow_callback}, s), do: {:noreply, s}

  def handle_info({:DOWN, ref, :process, _, _}, %{step_ticket: %{monitor: ref}} = s),
    do: {:noreply, %{s | step_ticket: nil}}

  def handle_info({:DOWN, ref, :process, pid, _}, s),
    do: Owner.worker_down(s, ref, pid)

  @impl true
  def terminate(_, s),
    do: Owner.terminate(s)

  @impl true
  def handle_call({:claim_composition, record}, _, s),
    do: Claims.claim_record(s, record)

  def handle_call(:attempt_deadline, _, s),
    do: Claims.attempt_deadline(s)

  def handle_call(:lease_status, _, s), do: Claims.lease_status(s)

  def handle_call(:failure_status, from, s),
    do: handle_call(:lease_status, from, Checkpoints.observe_cancellation(s))

  def handle_call({:observe_attempt, ids}, {owner, _}, %{owner: owner} = s),
    do: {:reply, :ok, %{s | pause_trace: ids}}

  def handle_call({:bind_composition_scope, root}, {owner, _}, s),
    do: Claims.bind_composition_scope(s, root, owner)

  def handle_call({:restore_nodes10, root, nodes}, {owner, _}, %{owner: owner} = s),
    do: Structural.restore_nodes(s, root, nodes)

  def handle_call({:open_structural, run, command, record}, _, s),
    do: Claims.open_structural(s, run, command, record)

  def handle_call({:open, _, _}, _, %{config: %{kind: :composition}} = s),
    do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call({:open_resume, _, _, _, _, _}, _, %{config: %{kind: :composition}} = s),
    do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call({:open, run, frame}, _, s),
    do: Claims.open_run(s, run, frame)

  def handle_call({:open_resume, scope, nodes, record, reference, job_notice_turn?}, _, s),
    do: Claims.open_resume(s, scope, nodes, record, reference, job_notice_turn?)

  def handle_call(:reference, _, s), do: {:reply, Checkpoints.ref(s.record, s.config), s}

  def handle_call(:follow_up_owner, _, s), do: FollowUps.owner(s)

  def handle_call(:confirmed_snapshot, _, s),
    do: Checkpoints.confirmed_snapshot(s)

  def handle_call(:confirmed_record, _, s), do: {:reply, s.record, s}

  def handle_call({:interrupted_tool, run, request, call_id}, _, s),
    do: Effects.interrupted_tool(s, run, request, call_id)

  def handle_call(
        :release_interrupted_tool,
        {owner, _},
        %{owner: owner, interrupted_tool: id, checkpoint: %{pending: nil}} = s
      )
      when is_binary(id),
      do: Effects.release_interrupted_tool(s, id)

  def handle_call(:release_interrupted_tool, _, s), do: {:reply, :ok, s}

  def handle_call(:pending, _, s),
    do: Checkpoints.pending(s)

  def handle_call({:delegate_definitions, catalog}, {owner, _}, %{owner: owner} = s),
    do: {:reply, :ok, %{s | delegate_definitions: catalog}}

  def handle_call({:delegate_definition, descriptor}, _, s),
    do: {:reply, ExAgent.Continuation.Delegation.lookup(s.delegate_definitions, descriptor), s}

  def handle_call({:worker_begin, run, role, call_id}, {pid, _}, s),
    do: Owner.worker_begin(s, run, role, call_id, pid)

  def handle_call({:worker_done, identity}, {pid, _}, s),
    do: Owner.worker_done(s, identity, pid)

  def handle_call({:drain_node, id}, from, s),
    do: Owner.drain_node(s, id, from)

  def handle_call({:flow_checkpoint, operation, data}, {owner, _}, %{owner: owner} = s),
    do: Workflow.flow_checkpoint(s, operation, data)

  def handle_call({:flow_callback, operation, callback}, {owner, _} = from, %{owner: owner} = s)
      when operation in ~w(flow_select_begin flow_merge_begin) and is_function(callback, 0),
      do: Workflow.flow_callback(s, operation, callback, from)

  def handle_call({:flow_branch_done, id}, {owner, _}, %{owner: owner} = s),
    do: Workflow.flow_branch_done(s, id)

  def handle_call(
        {:step_descriptor, definition, step_id, _deadline},
        {owner, _},
        %{record: %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 11}}}}} = s
      ),
      do: Workflow.branch_descriptor(s, definition, step_id, owner)

  def handle_call(
        {:step_descriptor, definition, step_id, deadline},
        {owner, _} = from,
        %{config: %{kind: :composition}, owner: owner} = s
      ),
      do: Workflow.step_descriptor(s, definition, step_id, deadline, from)

  def handle_call({:release_step, ticket}, {owner, _}, s),
    do: Workflow.release_step(s, ticket, owner)

  def handle_call(
        {:attach_step, ticket, run, options},
        {owner, _},
        %{config: %{kind: :composition}} = s
      ),
      do: Workflow.attach_step_ticket(s, ticket, run, options, owner)

  def handle_call(_, _, %{config: %{kind: :composition}, record: nil} = s),
    do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call(
        _,
        _,
        %{
          config: %{kind: :composition},
          record: %{"execution" => %{"progress" => %{"runtime" => %{"cursor" => "empty"}}}}
        } = s
      ),
      do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call({:saved, run_id, id}, _, s),
    do: Effects.saved(s, run_id, id)

  def handle_call({:fail_turn, run}, {owner, _}, %{owner: owner} = s),
    do: Settlement.fail_turn(s, run)

  def handle_call(_, _, %{checkpoint: %{pending: pending}} = s) when not is_nil(pending),
    do: {:reply, {:error, :checkpoint_pending}, s}

  def handle_call(
        {:observed_outcome, run, %{status: :failed} = part, _},
        _,
        %{record: %{"execution" => %{"state" => "uncertain", "progress" => progress}}} = s
      ) do
    runtime = progress["runtime"]

    reason =
      if match?(%{"frame_version" => 3}, runtime) and
           Frame.child_for(runtime, run.run_id, run.model_request_id, part.tool_call_id),
         do: :execution_uncertain,
         else: :execution_not_claimed

    {:reply, {:error, reason}, s}
  end

  def handle_call(_, _, %{record: %{"execution" => %{"state" => state}}} = s)
      when state != "claimed",
      do: {:reply, {:error, :execution_not_claimed}, s}

  def handle_call(
        request,
        from,
        %{
          record: %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => version}}}}
        } = s
      )
      when version in [10, 11],
      do: Structural.handle10(request, from, s)

  def handle_call({:output_resolution, _, _, _, _}, _, s), do: {:reply, :ok, s}

  def handle_call(
        {:job_refuse_request, attempt, run_id, refusal, certified_preparation?},
        {owner, _},
        %{owner: owner} = s
      ),
      do: FollowUps.refuse_request(s, attempt, run_id, refusal, certified_preparation?)

  def handle_call({:model_begin, run}, _, s),
    do: Effects.model_begin(s, run)

  def handle_call({:model_done, run, response_json}, _, s),
    do: Effects.model_done(s, run, response_json)

  def handle_call({:model_retry, run, response_json, response}, _, s),
    do: Effects.model_retry(s, run, response_json, response)

  def handle_call({:batch, run}, _, s),
    do: Effects.batch(s, run)

  def handle_call({:admit, run, call, tool, edited, certificate, reserved?}, _, s),
    do: Effects.admit(s, run, call, tool, edited, certificate, reserved?)

  def handle_call({:tool_output_checked, run, id, certificate}, _, s),
    do: Effects.tool_output_checked(s, run, id, certificate)

  def handle_call({:observed_outcome, run, part, input}, _, s),
    do: Effects.observed_outcome(s, run, part, input)

  def handle_call({:outcome, run, part}, _, s),
    do: Effects.outcome(s, run, part)

  def handle_call({:tool_outcome, run, part}, _, s), do: Effects.tool_outcome(s, run, part)

  def handle_call({:pause, run, parts}, _, s),
    do: Settlement.pause(s, run, parts)

  def handle_call({:settle, run, parts, controls}, _, s),
    do: Settlement.settle(s, run, parts, controls)

  def handle_call({:handoff_args, run, call, target}, {owner, _}, %{owner: owner} = s),
    do: {:reply, HandoffJournal.args(s.record, run, call, target), s}

  def handle_call({:handoff, run, target, call, input}, {owner, _}, %{owner: owner} = s),
    do: Effects.handoff(s, run, target, call, input)

  def handle_call({:tool_resolution, run, parts, controls, settle_error, failure}, _, s),
    do: Delegation.tool_resolution(s, run, parts, controls, settle_error, failure)

  def handle_call({:guardrail_failed, run, verdict}, {owner, _}, %{owner: owner} = s),
    do: Settlement.guardrail_failed(s, run, verdict)

  def handle_call({:finish, run, output}, _, s),
    do: Settlement.finish(s, run, output)

  def handle_call({:child, parent, call}, _, s),
    do: Delegation.child(s, parent, call)

  def handle_call({:attach, parent, run, call, config, options}, {owner, _}, s),
    do: Delegation.attach(s, parent, run, call, config, options, owner)
end
