defmodule ExAgent.Continuation.Writer do
  @moduledoc false
  use GenServer
  alias ExAgent.{ExecutionScope, Message, Retention, Store}
  alias ExAgent.MCP.Input, as: MCPInput

  alias ExAgent.Continuation.{
    Approval,
    Authority,
    Budget,
    Checkpoint,
    Deferral,
    Frame,
    GuardrailEvidence,
    HandoffJournal,
    JobAdmission,
    Lease,
    Outcome,
    OutputResolution,
    OutcomeReservation,
    Record,
    ToolEvidence,
    Transition,
    Retry,
    RequestData
  }

  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Coordination.Flow
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.Run.ToolBudget
  alias ExAgent.Server.{AcceptedRows, Snapshot}
  alias ExAgent.Store.FollowUps

  @max_renewal_timer_ms 86_400_000

  # Documented agent configuration keys (see the durability guide).
  @agent_keys ~w(store id durability definition policy model_ref model_codec expires_at
                 lease_ms deadline_at active_time_limit_ms max_checkpoint_bytes
                 rehydrate_tools)a
  # Set by ExAgent.Server for the runs it owns; its `:continuation` option rejects them.
  @runtime_keys ~w(on_writer on_snapshot_fence on_stale_lease snapshot_fence request_id snapshot_base_usage
                   snapshot_metadata snapshot_output_guarded snapshot_history_limit job_result attempt_id)a

  def config(nil), do: {:ok, nil}

  def config(%{kind: :composition} = config) do
    allowed =
      ~w(kind composition store id definition policy durability expires_at lease_ms deadline_at active_time_limit_ms max_checkpoint_bytes on_writer)a

    with true <- Enum.all?(Map.keys(config), &(&1 in allowed)),
         {:ok, binding} <- ExAgent.Coordination.Composition.trusted_binding(config[:composition]),
         true <- config[:definition] === Map.take(binding, ~w(id version)),
         true <- Record.reference?(config[:policy]) and Record.text?(config[:id]),
         true <- Map.has_key?(config, :expires_at),
         true <-
           Record.nullable_timestamp?(config[:expires_at]) and
             Record.nullable_timestamp?(config[:deadline_at]),
         true <- Lease.duration?(config[:lease_ms]),
         true <- Budget.valid?(Budget.new(config[:active_time_limit_ms])),
         true <-
           is_integer(Map.get(config, :max_checkpoint_bytes, Record.max_bytes())) and
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()) in 1..Record.max_bytes(),
         true <- is_nil(config[:on_writer]) or is_function(config[:on_writer], 1),
         :ok <- Store.require_continuation(config[:store], config[:durability]) do
      {:ok, config}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  def config(config) when is_map(config) do
    with true <- Enum.all?([:definition, :policy, :model_ref], &Record.reference?(config[&1])),
         %{dump: dump, load: load} = codec <- config[:model_codec],
         true <- Record.exact?(codec, [:dump, :load]),
         true <- is_function(dump, 1) and is_function(load, 2),
         true <- is_nil(config[:rehydrate_tools]) or is_function(config[:rehydrate_tools], 1) do
      agent_runtime_config(config)
    else
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  def config(_), do: {:error, :invalid_continuation_configuration}

  @doc false
  def agent_runtime_config(config) do
    with true <- Enum.all?(Map.keys(config), &(&1 in (@agent_keys ++ @runtime_keys))),
         true <- Record.text?(config[:id]) and Map.has_key?(config, :expires_at),
         true <-
           Record.nullable_timestamp?(config[:expires_at]) and
             Record.nullable_timestamp?(config[:deadline_at]),
         true <- Lease.duration?(config[:lease_ms]),
         true <- Budget.valid?(Budget.new(config[:active_time_limit_ms])),
         true <-
           is_integer(Map.get(config, :max_checkpoint_bytes, Record.max_bytes())) and
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()) in 1..Record.max_bytes(),
         true <- runtime_values?(config),
         :ok <- Store.require_continuation(config[:store], config[:durability]) do
      {:ok, config}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  @doc false
  # Keys that ExAgent.Server adds to an agent configuration for its own runs.
  def runtime_keys, do: @runtime_keys

  defp runtime_values?(config) do
    (is_nil(config[:on_writer]) or is_function(config[:on_writer], 1)) and
      (is_nil(config[:on_snapshot_fence]) or is_function(config[:on_snapshot_fence], 2)) and
      (is_nil(config[:on_stale_lease]) or is_function(config[:on_stale_lease], 0)) and
      valid_fence?(config[:snapshot_fence]) and
      config[:job_result] in [nil, true] and
      (is_nil(config[:request_id]) or Record.text?(config[:request_id])) and
      (is_nil(config[:attempt_id]) or Record.text?(config[:attempt_id])) and
      (is_nil(config[:snapshot_base_usage]) or match?(%Usage{}, config[:snapshot_base_usage])) and
      (is_nil(config[:snapshot_metadata]) or is_map(config[:snapshot_metadata])) and
      (is_nil(config[:snapshot_history_limit]) or
         Retention.limit?(config[:snapshot_history_limit])) and
      config[:snapshot_output_guarded] in [nil, true, false]
  end

  defp valid_fence?(nil), do: true
  defp valid_fence?(:absent), do: true
  defp valid_fence?({:fork_seed, digest}), do: Record.text?(digest)

  defp valid_fence?(%{record_id: id, revision: rev}),
    do: is_binary(id) and is_integer(rev) and rev >= 0

  defp valid_fence?(_), do: false

  def snapshot_fence(nil), do: :absent

  def snapshot_fence(record) do
    # A pause and final output can share a model step (and snapshot revision).
    {:ok, digest} = Record.digest(record["snapshot"])
    %{record_id: record["record_id"], revision: record["snapshot"]["revision"], digest: digest}
  end

  def check_fence(%{snapshot_fence: expected}, record) do
    if expected == snapshot_fence(record), do: :ok, else: {:error, :superseded}
  end

  def check_fence(_, _), do: :ok

  def close(pid, %{on_snapshot_fence: notify}) when is_pid(pid) and is_function(notify, 2) do
    case call(pid, :confirmed_snapshot) do
      {%{record_id: _} = fence, projection} -> notify.(fence, projection)
      _ -> :ok
    end

    stop(pid)
  end

  def close(pid, _), do: stop(pid)

  def bind_run_options(opts) do
    if config = opts[:continuation] do
      config = ExAgent.Testing.bind_policy(config, opts[:fixture])
      bind_deadline(Keyword.put(opts, :continuation, config), config)
    else
      opts
    end
  end

  defp bind_deadline(opts, config) do
    if is_map(config) and is_integer(opts[:deadline]) and
         Record.nullable_timestamp?(Map.get(config, :deadline_at)) do
      utc =
        max(
          System.system_time(:millisecond) + opts[:deadline] - System.monotonic_time(:millisecond),
          0
        )

      deadline = if is_integer(config[:deadline_at]), do: min(utc, config.deadline_at), else: utc
      Keyword.put(opts, :continuation, Map.put(config, :deadline_at, deadline))
    else
      opts
    end
  end

  def deadline(opts) do
    case opts[:continuation] do
      nil ->
        opts[:deadline]

      config ->
        now = System.monotonic_time(:millisecond)

        remaining =
          case opts[:continuation_record] do
            nil ->
              config[:active_time_limit_ms]

            r ->
              r["execution"]["progress"]
              |> Budget.tighten(config[:active_time_limit_ms])
              |> get_in(["active_budget", "remaining_ms"])
          end

        Authority.minimum(opts[:deadline], if(remaining, do: now + remaining))
    end
  end

  def open(state, config, record \\ nil, reference \\ nil)

  def open(run, %{kind: :composition} = config, record, nil) do
    with {:ok, config} <- config(config),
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
           Retention.bytes(token(config, :absent, command)) <=
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()),
         {:ok, checkpoint} <- Checkpoint.new(config.store, :agent, config.id, config.durability),
         :ok <- ExecutionScope.mark_durable(run.execution_scope),
         {:ok, pid} <- GenServer.start_link(__MODULE__, {self(), config, checkpoint}) do
      case register_owner(pid, config) do
        :ok ->
          case call(pid, {:open_structural, run, command, record}) do
            {:ok, data} -> {:ok, pid, data}
            {:error, reason} -> {:ok, pid, {:error, reason}}
          end

        error ->
          stop(pid)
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
         {:ok, pid} <- GenServer.start_link(__MODULE__, {self(), config, checkpoint}) do
      case register_owner(pid, config) do
        :ok ->
          case GenServer.call(pid, open_request(state, frame, record, reference), :infinity) do
            {:ok, attempt_id} -> {:ok, pid, attempt_id}
            {:error, reason} -> {:ok, pid, {:error, reason}}
          end

        {:error, _} = error ->
          stop(pid)
          error
      end
    end
  end

  defp open_request(state, frame, nil, nil), do: {:open, state, frame}

  defp open_request(state, _frame, record, reference),
    do:
      {:open_resume, state.execution_scope, state.continuation_nodes, record, reference,
       job_notice_turn?(state)}

  defp job_notice_turn?(run) do
    # The canonical request also identifies the turn after restore or handoff.
    case Enum.at(ExAgent.Run.Handoff.messages(run), ExAgent.Run.Handoff.origin_index(run)) do
      %Message.Request{parts: parts} -> Enum.any?(parts, &is_struct(&1, Part.JobNotice))
      _ -> false
    end
  end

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

  def stop(nil), do: :ok

  def stop(pid) do
    if Process.alive?(pid) do
      call(pid, :release_interrupted_tool)
      GenServer.stop(pid)
    end
  catch
    :exit, _ -> :ok
  end

  def model_begin(nil, _), do: :ok
  def model_begin(pid, state), do: call(pid, {:model_begin, state})

  @doc false
  def check_request_projection(%{continuation_version: version} = run) when version in [10, 11],
    do: ExAgent.Continuation.PlanProjection.check_live(run)

  def check_request_projection(_), do: :ok

  def model_done(nil, _), do: :ok

  def model_done(pid, run) do
    with {:ok, response_json} <- Message.checkpoint_response_json(List.last(run.messages)),
         do: call(pid, {:model_done, run, response_json})
  end

  def output_resolution(nil, _, _, _, _), do: :ok

  def output_resolution(pid, run, decision, parts, output),
    do: call(pid, {:output_resolution, run, decision, parts, output})

  def reject_output(run, output_call, parts, reason),
    do: call(run.continuation, {:reject_output, run, output_call, parts, reason})

  def batch(nil, _), do: :ok
  def batch(pid, state), do: call(pid, {:batch, state})
  def saved(nil, _, _), do: nil
  def saved(pid, run_id, id), do: call(pid, {:saved, run_id, id})

  def admit(pid, state, call, tool),
    do: admit_tool(pid, state, call, tool, nil, nil)

  # Second admission of an edited call, with the reviewer's arguments revalidated.
  def admit_edited(pid, state, call, tool, args),
    do: admit_tool(pid, state, call, tool, args, nil)

  def admit_checked(pid, state, call, tool, edited, certificate),
    do: admit_tool(pid, state, call, tool, edited, certificate)

  defp admit_tool(pid, state, tool_call, tool, edited, certificate) do
    request = {:admit, state, tool_call, tool, edited, certificate, false}

    case call(pid, request) do
      :reserve_tool_budget ->
        # Keep adapter IO in the tool worker. The writer checks the same
        # authority and durable binding again before journaling the intent.
        case ToolBudget.reserve(tool, state, tool_call) do
          {:ok, hold} ->
            case call(pid, put_elem(request, 6, true)) do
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

  def tool_output_checked(pid, run, id, certificate),
    do: call(pid, {:tool_output_checked, run, id, certificate})

  def outcome(nil, _, _), do: :ok
  def outcome(pid, state, part), do: call(pid, {:outcome, state, part})
  def pause(pid, state, parts), do: call(pid, {:pause, state, parts})
  def finish(nil, _, _), do: :ok
  # Encoding may invoke application protocols. Keep it in the run process.
  def finish(pid, %{job_result: true, parent_run_id: nil} = state, output),
    do: call(pid, {:finish, state, ExAgent.Jobs.result_text(output, 65_536)})

  def finish(pid, state, output), do: call(pid, {:finish, state, output})

  def guardrail_failed(pid, run, verdict), do: call(pid, {:guardrail_failed, run, verdict})

  def fail_turn(_, reason) when reason in [:cancelled, :superseded, :follow_up_not_pending],
    do: :ok

  def fail_turn(_, {:continuation_checkpoint_failed, _}), do: :ok

  def fail_turn(
        %{continuation: pid, parent_run_id: nil, continuation_version: version} = run,
        {:tool_execution_failed, _, _}
      )
      when is_pid(pid) and version not in [10, 11],
      do: call(pid, {:fail_turn, run})

  def fail_turn(
        %{
          continuation: pid,
          settle_failed_turn?: true,
          parent_run_id: nil
        } = run,
        reason
      )
      when is_pid(pid),
      do: if(Lease.failure?(reason), do: :ok, else: call(pid, {:fail_turn, run}))

  def fail_turn(_, _), do: :ok
  def failed(pid), do: call(pid, :failed)

  def interrupted_tool(pid, run, call_id),
    do: call(pid, {:interrupted_tool, run.run_id, run.model_request_id, call_id})

  # Only call from a request gate that refused before begin_effect.
  def reject_request(%{continuation: pid} = run, reason)
      when is_pid(pid) and run.continuation_version in [10, 11],
      do: call(pid, {:reject_request, run.attempt_id, run.run_id, reason})

  def reject_request(%{job_result: true, continuation: pid, parent_run_id: nil} = run, reason)
      when is_pid(pid) do
    # Instructions and request hooks may already have run before the quota
    # gate. An empty journal alone cannot certify their replay safety.
    case JobAdmission.refusal(reason) do
      nil ->
        :ok

      refusal ->
        call(
          pid,
          {:job_refuse_request, run.attempt_id, run.run_id, refusal,
           retryable_job_preparation?(run)}
        )
    end
  end

  def reject_request(_, _), do: :ok

  defp retryable_job_preparation?(run) do
    is_nil(run.on_progress) and is_nil(run.on_event) and
      not Enum.any?(run.agent.instructions, &is_function(&1, 1)) and
      not Enum.any?(run.capabilities, fn cap ->
        module = if is_atom(cap), do: cap, else: cap.__struct__

        function_exported?(module, :instructions, 2) or
          function_exported?(module, :before_model_request, 3)
      end)
  end

  def child(pid, run, call), do: call(pid, {:child, run, call})

  def attach(pid, parent, run, call, config, options),
    do: call(pid, {:attach, parent, run, call, config, options})

  def observed_outcome(nil, run, part, input) do
    ExecutionScope.contribute(
      run.execution_scope,
      {run.model_request_id, part.tool_call_id},
      input
    )

    :ok
  end

  def observed_outcome(pid, run, part, input),
    do: call(pid, {:observed_outcome, run, part, input})

  # The retry budget per tool name of the current batch. Frame10/11 read the
  # persisted batch: a batch opened by 2.x keeps a zero budget for an unoffered
  # name.
  def limits(pid, %{continuation_version: version} = state)
      when not is_nil(pid) and version in [10, 11] do
    case call(pid, {:limits10, state}) do
      %{} = limits -> limits
      _ -> ExAgent.Continuation.ToolEvidence.batch(state)["limits"]
    end
  end

  def limits(_pid, state), do: ExAgent.Continuation.ToolEvidence.batch(state)["limits"]

  def tool_resolution(nil, _, _, _, _), do: :ok

  def tool_resolution(pid, run, parts, controls, settle_error),
    do: call(pid, {:tool_resolution, run, parts, controls, settle_error})

  def settle(nil, _, parts, _), do: {parts, nil}

  def settle(pid, state, parts, controls) do
    case call(pid, {:settle, state, parts, controls}) do
      {:ok, retained} -> {retained, nil}
      {:settled, retained, reason} -> {retained, reason}
      {:error, reason} -> {parts, reason}
    end
  end

  def handoff_args(pid, run, call, target),
    do: call(pid, {:handoff_args, run, call, target})

  def handoff(pid, next, target, call, input),
    do: call(pid, {:handoff, next, target, call, input})

  def reference(pid), do: call(pid, :reference)
  def confirmed_record(pid), do: call(pid, :confirmed_record)
  def pending(pid), do: call(pid, :pending)

  def record_metadata(record, config, token \\ nil) do
    %{
      token: token,
      max_bytes: Map.get(config, :max_checkpoint_bytes, Record.max_bytes()),
      record_bytes: if(record, do: Retention.bytes(record), else: 0),
      record_json_bytes: if(record, do: byte_size(Jason.encode!(record)), else: 0),
      historical_uncertainty: if(record, do: Retry.summary(record["execution"])),
      effect_attempts:
        if(record,
          do:
            Enum.frequencies_by(
              Enum.filter(
                Map.values(record["execution"]["effects"]),
                &(&1["intent"]["payload"]["phase"] in ~w(dispatch model_dispatch))
              ),
              & &1["intent"]["kind"]
            ),
          else: %{}
        )
    }
  end

  def claim_composition(record, config) do
    with :ok <- structural_claim_capacity(record, config),
         {:ok, checkpoint} <- Checkpoint.new(config.store, :agent, config.id, config.durability),
         {:ok, pid} <- GenServer.start_link(__MODULE__, {self(), config, checkpoint}) do
      case call(pid, {:claim_composition, record}) do
        {:ok, claimed} ->
          {:ok, pid, claimed}

        error ->
          token =
            case pending(pid) do
              %{token: token} -> token
              _ -> nil
            end

          stop(pid)
          {:error, {:composition_claim_failed, error, token}}
      end
    end
  end

  def bind_composition_scope(pid, root), do: call(pid, {:bind_composition_scope, root})

  # The structural attempt's span is owned by the workflow, outside its leaves.
  def observe_attempt(pid, operation) do
    if ids = OpenTelemetry.pause_trace(operation), do: call(pid, {:observe_attempt, ids})
    :ok
  end

  def attempt_deadline(pid), do: call(pid, :attempt_deadline)
  def check_lease(pid), do: call(pid, :lease_status)

  def failure_reason(_, :cancelled), do: :cancelled

  def failure_reason(pid, reason) when is_pid(pid) do
    case {call(pid, :failure_status), reason} do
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

  # Data-only restore inspection. It intentionally does not reconstruct Scope
  # authority or turn an in-flight model intent into permission to repeat IO.
  def step_status(record, config, step_id) do
    with {:ok, %{kind: :composition} = config} <- config(config),
         :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         frame = record["execution"]["progress"]["runtime"],
         :ok <-
           ExAgent.Coordination.Composition.validate_binding(config.composition, frame["binding"]),
         true <- record["execution"]["policy"] === config.policy,
         step when not is_nil(step) <- Enum.find(config.composition.steps, &(&1.id === step_id)),
         true <- step.id === step_id do
      case frame do
        %{"cursor" => "empty"} ->
          {:ok, %{status: :empty}}

        %{"frame_version" => 10, "children" => children} ->
          {id, child} = Enum.find(children, fn {_, c} -> c["link"]["step_id"] === step_id end)

          status =
            cond do
              child["status"] == "completed" -> :completed
              child["frame"]["run_step"] == 0 -> :input_confirmed
              true -> :running
            end

          {:ok,
           %{
             status: status,
             run_id: id,
             input: child["link"]["input"],
             output: child["result"],
             output_omitted: child["result_omitted"],
             frame: child["frame"],
             snapshot: child["snapshot"]
           }}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_composition_step}
    end
  end

  def step_descriptor(pid, definition, step_id),
    do: call(pid, {:step_descriptor, definition, step_id})

  def attach_step(pid, ticket, run, options), do: call(pid, {:attach_step, ticket, run, options})

  def release_step(pid, ticket), do: call(pid, {:release_step, ticket})

  def delegate_definitions(pid, catalog), do: call(pid, {:delegate_definitions, catalog})
  def delegate_definition(pid, descriptor), do: call(pid, {:delegate_definition, descriptor})
  def call10(pid, run, id), do: call(pid, {:call10, run, id})

  def phase10(pid, run, id, operation, data \\ %{}),
    do: call(pid, {:phase10, run, id, operation, data})

  def consume10(pid, run, operation), do: call(pid, {:consume10, run, operation})

  def worker_begin(pid, run, role, call_id \\ nil),
    do: call(pid, {:worker_begin, run, role, call_id})

  def worker_done(pid, identity), do: call(pid, {:worker_done, identity})
  def drain_node(pid, run_id), do: call(pid, {:drain_node, run_id})

  def restore_nodes10(pid, root, nodes), do: call(pid, {:restore_nodes10, root, nodes})

  def flow_checkpoint(pid, operation, data), do: call(pid, {:flow_checkpoint, operation, data})

  def follow_up_owner(pid) when is_pid(pid), do: call(pid, :follow_up_owner)
  def follow_up_owner(_), do: {:error, :follow_up_requires_conversation}

  def flow_branch_done(pid, id) do
    with :ok <- drain_node(pid, "branch:" <> id), do: call(pid, {:flow_branch_done, id})
  end

  defp call(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    :exit, _ -> {:error, :continuation_owner_lost}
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
    status
    |> Map.put(:state, :continuation_writer)
    |> Map.put(:message, :redacted)
    |> Map.put(:log, [])
    |> Map.update(:reason, :redacted, &Retention.reason/1)
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = s), do: {:stop, :normal, s}

  def handle_info({:renew_lease, advance_ms}, s), do: {:noreply, renew_lease(s, advance_ms)}

  def handle_info({:DOWN, ref, :process, _, _}, %{step_ticket: %{monitor: ref}} = s),
    do: {:noreply, %{s | step_ticket: nil}}

  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    workers =
      Map.new(s.workers, fn {identity, worker} ->
        {identity,
         if(worker.monitor == ref and worker.pid == pid,
           do: Map.put(worker, :down, true),
           else: worker
         )}
      end)
      |> Map.reject(fn {_, w} -> w.done and w.down end)

    s = %{s | workers: workers}

    {ready, waiting} =
      Enum.split_with(s.drain_waiters, fn {_, id} ->
        drained10(s, id) != :waiting
      end)

    Enum.each(ready, fn {from, id} ->
      GenServer.reply(from, drained10(s, id))
    end)

    {:noreply, %{s | drain_waiters: waiting}}
  end

  @impl true
  def terminate(_, s) do
    Enum.each(s.workers, fn {_, w} ->
      if not w.down, do: Process.exit(w.pid, :kill)
    end)
  end

  @impl true
  def handle_call({:claim_composition, record}, _, s) do
    {reply, next} = claim(%{s | record: record})
    {:reply, reply, next}
  end

  def handle_call(:attempt_deadline, _, s) do
    reply = with :ok <- Lease.check(s.lease), do: {:ok, s.attempt_deadline}
    {:reply, reply, s}
  end

  def handle_call(:lease_status, _, %{record: %{"execution" => %{"state" => "cancelled"}}} = s),
    do: {:reply, {:error, :cancelled}, s}

  def handle_call(:lease_status, _, s), do: {:reply, Lease.check(s.lease), s}

  def handle_call(:failure_status, from, s),
    do: handle_call(:lease_status, from, observe_cancellation(s))

  def handle_call({:observe_attempt, ids}, {owner, _}, %{owner: owner} = s),
    do: {:reply, :ok, %{s | pause_trace: ids}}

  def handle_call({:bind_composition_scope, root}, {owner, _}, s) do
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

  def handle_call({:restore_nodes10, root, nodes}, {owner, _}, %{owner: owner} = s) do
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

  def handle_call({:open_structural, run, command, record}, _, s) do
    s = %{s | scope: run.execution_scope}

    {reply, s} =
      if is_nil(record) do
        write_command(s, :absent, command)
      else
        {{:ok, record}, %{s | record: record}}
      end

    {reply, s} = if match?({:ok, _}, reply), do: claim(s), else: {reply, s}
    {:reply, reply, s}
  end

  def handle_call({:open, _, _}, _, %{config: %{kind: :composition}} = s),
    do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call({:open_resume, _, _, _, _, _}, _, %{config: %{kind: :composition}} = s),
    do: {:reply, {:error, :unsupported_operation}, s}

  def handle_call({:open, run, frame}, _, s) do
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
        job_notice_turn?: job_notice_turn?(run)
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
          write(s, "start", start_payload(s, run, execution))

        {:ok, _} ->
          {{:error, :continuation_pending}, s}

        {:error, reason} ->
          {{:error, reason}, s}
      end

    {reply, s} = if match?({:ok, _}, reply), do: claim(s), else: {reply, s}
    {reply, s} = admission_conflict(reply, s)
    {:reply, open_attempt(reply), s}
  end

  def handle_call({:open_resume, scope, nodes, record, reference, job_notice_turn?}, _, s) do
    {reply, s} =
      case check_fence(s.config, record) do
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

  def handle_call(:reference, _, s), do: {:reply, ref(s.record, s.config), s}

  def handle_call(
        :follow_up_owner,
        _,
        %{
          config: %{store: store, id: id, on_snapshot_fence: notify},
          record: %{
            "execution" => %{"state" => "claimed", "run_id" => run, "attempt_id" => attempt}
          }
        } = s
      )
      when is_function(notify, 2) do
    {:reply, {:ok, {store, id, run, attempt, s.job_notice_turn?}}, s}
  end

  def handle_call(:follow_up_owner, _, s),
    do: {:reply, {:error, :follow_up_requires_conversation}, s}

  def handle_call(:confirmed_snapshot, _, s) do
    projection =
      case s.record do
        %{
          "record_version" => 1,
          "execution" => %{"state" => "failed"},
          "snapshot" => %{"message_history" => history} = snapshot
        } ->
          {:failed_turn, history, snapshot["accepted_rows"] || []}

        %{"snapshot" => %{"accepted_rows" => [_ | _] = rows, "message_history" => history}} ->
          {history, rows}

        _ ->
          {nil, []}
      end

    {:reply, {snapshot_fence(s.record), projection}, s}
  end

  def handle_call(:confirmed_record, _, s), do: {:reply, s.record, s}

  def handle_call({:interrupted_tool, run, request, call_id}, _, s) do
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

  def handle_call(
        :release_interrupted_tool,
        {owner, _},
        %{owner: owner, interrupted_tool: id, checkpoint: %{pending: nil}} = s
      )
      when is_binary(id) do
    # A structural owner can share the writer with sibling branches. Keep
    # their ability to acknowledge in-flight effects until the owner closes.
    if Enum.all?(s.workers, fn {_, worker} -> worker.down end) and
         s.record["execution"]["state"] == "claimed" and
         s.record["execution"]["effects"][id]["state"] == "running" do
      {reply, next} = write(s, "tool_interrupted", worker(s, %{"effect_id" => id}))
      {:reply, ok(reply), next}
    else
      {:reply, :ok, s}
    end
  end

  def handle_call(:release_interrupted_tool, _, s), do: {:reply, :ok, s}

  def handle_call(:pending, _, s) do
    token =
      case s.checkpoint.pending do
        nil -> nil
        {expected, command} -> token(s.config, expected, command)
      end

    {:reply, record_metadata(s.record, s.config, token), s}
  end

  def handle_call({:delegate_definitions, catalog}, {owner, _}, %{owner: owner} = s),
    do: {:reply, :ok, %{s | delegate_definitions: catalog}}

  def handle_call({:delegate_definition, descriptor}, _, s),
    do: {:reply, ExAgent.Continuation.Delegation.lookup(s.delegate_definitions, descriptor), s}

  def handle_call({:worker_begin, run, role, call_id}, {pid, _}, s) do
    root = root10(s)

    identity =
      {s.record["execution"]["attempt_id"], run.run_id, run.model_request_id, call_id, role}

    batch =
      root["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    branch? =
      root["frame_version"] == 11 and role == :branch and is_nil(call_id) and
        String.starts_with?(run.run_id, "branch:") and
        String.replace_prefix(run.run_id, "branch:", "") in root["flow"]["selected"]

    branch_count = Enum.count(s.workers, fn {{_, _, _, _, role}, _} -> role == :branch end)

    with true <- root["frame_version"] in [10, 11] and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         true <- root["frontier"]["state"] in ~w(open draining),
         nil <- root["frontier"]["fatal"],
         true <- branch? or (is_map(batch) and is_nil(batch["consumption"])),
         true <-
           (branch? and branch_count < root["binding"]["max_concurrency"]) or
             (role == :producer and is_nil(call_id)) or
             (role == :tool and Map.has_key?(batch["calls"], call_id)),
         false <- Map.has_key?(s.workers, identity) do
      worker = %{pid: pid, monitor: Process.monitor(pid), done: false, down: false}
      {:reply, {:ok, identity}, %{s | workers: Map.put(s.workers, identity, worker)}}
    else
      _ -> {:reply, {:error, :continuation_worker_admission_closed}, s}
    end
  end

  def handle_call({:worker_done, identity}, {pid, _}, s) do
    case s.workers[identity] do
      %{pid: ^pid, down: false} = worker ->
        {:reply, :ok, %{s | workers: Map.put(s.workers, identity, %{worker | done: true})}}

      _ ->
        {:reply, {:error, :invalid_continuation_worker}, s}
    end
  end

  def handle_call({:drain_node, id}, from, s) do
    case drained10(s, id) do
      :waiting -> {:noreply, %{s | drain_waiters: [{from, id} | s.drain_waiters]}}
      reply -> {:reply, reply, s}
    end
  end

  def handle_call({:flow_checkpoint, operation, data}, {owner, _}, %{owner: owner} = s) do
    root = root10(s)

    with true <- root["frame_version"] == 11 and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         :ok <- ExecutionScope.check(s.scope),
         :ok <- check_step_deadline(s),
         true <- s.workers == %{} do
      {reply, next} =
        case operation do
          "flow_drain" ->
            cond do
              Frame.call_fatal_closable10?(s.record) ->
                write10(s, "finish", %{"elapsed_ms" => elapsed(s)})

              root["frontier"]["reason"] == "approval" ->
                write_pause10(s)

              Frame.terminal_branches11?(root) ->
                {:ok, s}

              true ->
                {{:error, :continuation_uncertain}, s}
            end

          op when op in ~w(flow_merge flow_host_failed) ->
            write10(s, operation, Map.put(data, "elapsed_ms", elapsed(s)))

          _ ->
            write10(s, operation, data)
        end

      reply =
        if reply == :ok and operation in ~w(flow_select_begin flow_merge_begin),
          do: check_step_deadline(next),
          else: reply

      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_flow_checkpoint}, s}
    end
  end

  def handle_call({:flow_branch_done, id}, {owner, _}, %{owner: owner} = s) do
    root = root10(s)

    node =
      Enum.find_value(root["children"], fn {_, n} -> if n["link"]["step_id"] == id, do: n end)

    with true <- root["frame_version"] == 11 and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         :ok <- drained10(s, "branch:" <> id) do
      {reply, next} =
        cond do
          node["status"] in ~w(completed suspended failed cancelled) ->
            {:ok, s}

          is_nil(node) and id in root["flow"]["selected"] and
            root["frontier"]["state"] == "draining" and
            root["frontier"]["reason"] == "approval" and
              Frame.branch_drained?(s.record, id) ->
            # This selected worker reached DOWN without attaching a node or
            # admitting an effect. Its branch remains not_started for resume.
            {:ok, s}

          Frame.branch_closable11?(s.record, id) ->
            write10(s, "flow_branch_done", %{"branch_id" => id})

          root["frontier"]["reason"] == "fatal" and Frame.branch_drained?(s.record, id) ->
            # A sibling need not invent its own fatal. Keep its exact raw/source;
            # the root owner will close only after every branch DOWN and the
            # global original-record certificate proves all effects are known.
            {:ok, s}

          true ->
            {{:error, :continuation_uncertain}, s}
        end

      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_flow_branch}, s}
    end
  end

  def handle_call(
        {:step_descriptor, definition, step_id},
        {owner, _},
        %{record: %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 11}}}}} = s
      ) do
    root = root10(s)

    registered =
      Enum.any?(s.workers, fn {{_, id, _, _, role}, worker} ->
        role == :branch and id == "branch:" <> step_id and worker.pid == owner and not worker.down
      end)

    with nil <- s.checkpoint.pending,
         :ok <- ExAgent.Coordination.Composition.validate_binding(definition, root["binding"]),
         true <- registered and step_id in root["flow"]["selected"],
         true <- root["frontier"]["state"] == "open" and root["flow"]["phase"] == "running",
         false <- Enum.any?(root["children"], fn {_, n} -> n["link"]["step_id"] == step_id end),
         false <- Enum.any?(s.flow_tickets, fn {_, t} -> t.step.id == step_id end),
         :ok <- ExecutionScope.check(s.scope),
         :ok <- step_capacity(s),
         :ok <- step_journal_capacity(s.record),
         :ok <- check_step_deadline(s),
         {step_index, _, input} <- Frame.branch_descriptor11(root, step_id),
         step when is_map(step) <- Flow.branch_step(definition, step_id) do
      ticket = make_ref()

      descriptor = %{
        ticket: ticket,
        owner: owner,
        monitor: Process.monitor(owner),
        step: step,
        index: step_index,
        revision: s.record["revision"],
        input: input,
        deadline: step_deadline(s),
        parent: %{
          run_id: s.scope.run_id,
          root_run_id: s.scope.root_run_id,
          execution_scope: s.scope
        }
      }

      {:reply, {:ok, descriptor},
       %{s | flow_tickets: Map.put(s.flow_tickets, ticket, descriptor)}}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :flow_branch_unavailable}, s}
    end
  end

  def handle_call(
        {:step_descriptor, definition, step_id},
        {owner, _},
        %{config: %{kind: :composition}, owner: owner} = s
      ) do
    with nil <- s.checkpoint.pending,
         nil <- s.step_ticket,
         :ok <-
           ExAgent.Coordination.Composition.validate_binding(
             definition,
             s.record["execution"]["progress"]["runtime"]["binding"]
           ),
         frame = s.record["execution"]["progress"]["runtime"],
         index = length(step_nodes(frame)),
         step when not is_nil(step) <-
           Enum.at(
             definition.steps,
             if(frame["cursor"] == "completed", do: index - 1, else: index)
           ),
         true <- step.id === step_id do
      frame = s.record["execution"]["progress"]["runtime"]

      case {frame["cursor"], s.record["execution"]["state"]} do
        {cursor, "claimed"} when cursor in ["empty", "between_steps"] ->
          with :ok <- ExecutionScope.check(s.scope),
               :ok <- step_capacity(s),
               :ok <- step_journal_capacity(s.record),
               :ok <- check_step_deadline(s),
               true <- Enum.all?(frame["children"], fn {_, c} -> is_nil(c["result_omitted"]) end),
               {:ok, input} <- retained_step_input(step, frame, s),
               :ok <- check_step_deadline(s) do
            ticket = make_ref()

            descriptor = %{
              ticket: ticket,
              owner: owner,
              monitor: Process.monitor(owner),
              step: step,
              index: index,
              revision: s.record["revision"],
              input: input,
              deadline: step_deadline(s),
              parent: %{
                run_id: s.scope.run_id,
                root_run_id: s.scope.root_run_id,
                execution_scope: s.scope
              }
            }

            {:reply, {:ok, descriptor}, %{s | step_ticket: descriptor}}
          else
            {:error, reason} -> {:reply, {:error, Retention.reason(reason)}, s}
            _ -> {:reply, {:error, :omitted_payload_history}, s}
          end

        {"completed", "completed"} ->
          child = Enum.max_by(Map.values(frame["children"]), & &1["link"]["index"])

          reply =
            if child["result_omitted"],
              do: {:error, :omitted_payload_history},
              else: {:completed, child["result"]}

          {:reply, reply, s}

        _ ->
          {:reply, {:error, :composition_step_in_progress}, s}
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :composition_step_unavailable}, s}
    end
  end

  def handle_call({:release_step, ticket}, {owner, _}, s) do
    case s.flow_tickets[ticket] || s.step_ticket do
      %{ticket: ^ticket, owner: ^owner, monitor: monitor}
      when is_nil(s.checkpoint.pending) ->
        Process.demonitor(monitor, [:flush])
        {:reply, :ok, %{s | step_ticket: nil, flow_tickets: Map.delete(s.flow_tickets, ticket)}}

      _ ->
        {:reply, {:error, :invalid_composition_step_ticket}, s}
    end
  end

  def handle_call(
        {:attach_step, ticket, run, options},
        {owner, _},
        %{config: %{kind: :composition}} = s
      ) do
    flow? = root10(s)["frame_version"] == 11
    s = if flow?, do: %{s | step_ticket: s.flow_tickets[ticket]}, else: s

    with %{
           ticket: ^ticket,
           owner: ^owner,
           step: step,
           input: input,
           revision: revision,
           index: index
         } <- s.step_ticket,
         nil <- s.checkpoint.pending,
         true <- flow? or revision === s.record["revision"],
         true <-
           flow? or index === length(step_nodes(s.record["execution"]["progress"]["runtime"])),
         true <- run.agent === step.agent and run.prompt === input,
         true <-
           if(flow?,
             do: root10(s)["frontier"]["state"] == "open" and root10(s)["cursor"] == "running",
             else: root10(s)["cursor"] in ["empty", "between_steps"]
           ),
         {:ok, run, options} <- restrict_node10(s, s.scope.run_id, run, options),
         path = ExAgent.Fixture.step_path(root10(s)["binding"], step.id),
         {:ok, scope} <-
           join_run(s.scope, run, Keyword.put(options, :fixture_step_path, path), owner) do
      case attach_step(
             %{s | flow_tickets: Map.delete(s.flow_tickets, ticket)},
             run,
             options,
             step,
             input,
             scope
           ) do
        {:reply, {:error, _}, %{checkpoint: %{pending: nil}} = next} = reply
        when not is_map_key(next.nodes, run.run_id) ->
          :ok = ExecutionScope.discard_empty_child(s.scope, scope)
          reply

        reply ->
          reply
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_composition_step}, s}
    end
  end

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

  def handle_call({:saved, run_id, id}, _, s) do
    node = Frame.node(s.record["execution"]["progress"]["runtime"], run_id)
    {:reply, saved_outcome(s.record, node, id), s}
  end

  def handle_call({:fail_turn, run}, {owner, _}, %{owner: owner} = s) do
    with %{"execution" => %{"state" => "claimed"} = execution} <- s.record,
         true <-
           is_nil(s.checkpoint.pending) and GuardrailEvidence.can_settle_failed_turn?(execution),
         {:ok, progress} <- frame_progress(s, run, "finish") do
      {reply, next} = close_failed_turn(s, run, Map.put(progress, "turn_failure", "settled"))
      {:reply, reply, next}
    else
      _ -> {:reply, :ok, s}
    end
  end

  def handle_call(_, _, %{checkpoint: %{pending: pending}} = s) when not is_nil(pending),
    do: {:reply, {:error, :checkpoint_pending}, s}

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
      do: handle10(request, from, s)

  def handle_call({:output_resolution, _, _, _, _}, _, s), do: {:reply, :ok, s}

  def handle_call(
        {:job_refuse_request, attempt, run_id, refusal, certified_preparation?},
        {owner, _},
        %{owner: owner} = s
      ) do
    execution = s.record["execution"]

    if s.config[:job_result] == true and execution["attempt_id"] == attempt and
         execution["run_id"] == run_id and JobAdmission.job?(s.record) do
      cond do
        certified_preparation? and JobAdmission.initial?(s.record) and
            JobAdmission.refusal?(refusal) ->
          budget = Budget.refund(execution["progress"], elapsed(s))["active_budget"]
          payload = worker(s, %{"refusal" => refusal, "active_budget" => budget})
          {reply, s} = write(s, "job_refuse_request", payload)
          {:reply, ok(reply), s}

        JobAdmission.hold?(refusal) ->
          payload = worker(s, %{"refusal" => refusal})

          # Keep the receipt capacity reserved for recovery and terminal writes.
          if command_capacity(s, "job_hold_request", payload) == :ok do
            {reply, s} = write(s, "job_hold_request", payload)
            {:reply, ok(reply), s}
          else
            {:reply, :ok, s}
          end

        true ->
          {:reply, :ok, s}
      end
    else
      {:reply, :ok, s}
    end
  end

  def handle_call({:model_begin, run}, _, s) do
    with :ok <- admit_request(run),
         {:ok, progress} <- frame_progress(s, run, "request"),
         {:ok, request_data} <-
           RequestData.capture(
             run,
             Frame.node(progress["runtime"], run.run_id),
             node_config(s, run.run_id)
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
           begin_effect(s, id, intent, %{"snapshot" => snapshot(run, s), "progress" => progress}) do
      # Compact with the committed journal after unwinding the call.
      {:reply, :ok, %{s | guardrail_checks: %{}}, :hibernate}
    else
      {:request_refused, _} = refusal -> {:reply, refusal, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
      {:error, reason, s} -> {:reply, {:error, reason}, s, :hibernate}
    end
  end

  def handle_call({:model_done, run, response_json}, _, s) do
    case frame_progress(s, run, "response") do
      {:ok, progress} ->
        payload =
          worker(s, %{
            "effect_id" => effect_id(run, "model", run.model_request_id),
            "outcome" =>
              Outcome.model(
                response_json,
                Frame.node(progress["runtime"], run.run_id)["model_data"]
              ),
            "snapshot" => snapshot(run, s),
            "progress" => progress
          })

        case outcome_capacity(s, payload) do
          :ok ->
            {reply, s} = write(s, "outcome", payload)
            {:reply, ok(reply), s}

          {:error, reason} ->
            model_without_frame(s, run, reason)
        end

      {:error, reason} ->
        model_without_frame(s, run, reason)
    end
  end

  def handle_call({:batch, run}, _, s) do
    result =
      with :ok <-
             ExecutionScope.admit_tools(
               run.execution_scope,
               run.model_request_id,
               length(Message.Response.tool_calls(List.last(run.messages)))
             ) do
        checkpoint(s, run, "batch")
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
  def handle_call({:admit, run, call, tool, edited, certificate, reserved?}, _, s) do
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
      "definition" => node_config(s, run.run_id).definition,
      "policy" => node_config(s, run.run_id).policy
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
          if is_nil(run.parent_run_id) and MCPInput.tool?(tool),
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

  def handle_call({:tool_output_checked, run, id, certificate}, _, s) do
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

  def handle_call({:observed_outcome, run, part, input}, _, s) do
    active = Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id))

    identity =
      if active == effect_id(run, "tool", part.tool_call_id),
        do: {run.model_request_id, part.tool_call_id},
        else: {run.model_request_id, part.tool_call_id, active}

    ExecutionScope.contribute(run.execution_scope, identity, input)
    handle_call({:outcome, run, part}, nil, s)
  end

  def handle_call({:outcome, run, part}, _, s) do
    case Frame.child_for(
           s.record["execution"]["progress"]["runtime"],
           run.run_id,
           run.model_request_id,
           part.tool_call_id
         ) do
      nil -> handle_call({:tool_outcome, run, part}, nil, s)
      {id, _} -> delegation_outcome(s, run, part, id, "raw")
    end
  end

  # The callable returned `{:defer, ...}`: its effect is confirmed as deferred,
  # with no frame outcome, so the batch pauses and the call is never re-invoked.
  def handle_call({:tool_outcome, run, %{status: :deferred} = part}, _, s) do
    {:ok, outcome} = Outcome.deferred(part.content)

    payload =
      worker(s, %{
        "effect_id" =>
          Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id)),
        "outcome" => outcome,
        "snapshot" => s.record["snapshot"],
        "progress" => s.record["execution"]["progress"]
      })

    case tool_command_capacity(s, "outcome", payload) do
      {:ok, s} ->
        {reply, s} = write(s, "outcome", payload)
        {:reply, ok(reply), s}

      {:error, reason} ->
        {:reply, {:error, reason}, s}
    end
  end

  # An argument-dependent delegate can be refused after building its
  # definition but before it has a child node or a dispatch intent.
  def handle_call({:tool_outcome, run, %{status: :not_executed} = part}, _, s) do
    case settle_tool_part(s, run, part, nil, nil) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, reason, next} -> {:reply, {:error, reason}, next}
    end
  end

  def handle_call({:tool_outcome, run, part}, _, s) do
    progress = s.record["execution"]["progress"]

    with {:ok, scope} <- Frame.export_scope(s.scope, progress["runtime"]) do
      {:ok, outcome} = Outcome.new(part)
      frame = Frame.put_outcome(progress["runtime"], run.run_id, part) |> Frame.with_scope(scope)
      progress = Map.put(progress, "runtime", frame)

      payload =
        worker(s, %{
          "effect_id" =>
            Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id)),
          "outcome" => outcome,
          "snapshot" => s.record["snapshot"],
          "progress" => progress
        })

      case tool_command_capacity(s, "outcome", payload) do
        {:ok, s} ->
          {reply, s} = write(s, "outcome", payload)
          {:reply, ok(reply), s}

        {:error, reason} ->
          bytes = Retention.bytes(part)

          if bytes <= Retention.max_measurement() do
            omitted = %{
              part
              | content: nil,
                payload_omitted: Retention.marker(:checkpoint, bytes, checkpoint_limit(s))
            }

            frame =
              s.record["execution"]["progress"]["runtime"]
              |> Frame.put_outcome(run.run_id, omitted)
              |> Frame.with_scope(scope)

            progress = Map.put(s.record["execution"]["progress"], "runtime", frame)
            {:ok, omitted_outcome} = Outcome.new(omitted)
            payload = %{payload | "progress" => progress, "outcome" => omitted_outcome}

            {reply, s} =
              case tool_command_capacity(s, "outcome", payload) do
                {:ok, reserved} -> write(reserved, "outcome", payload)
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
            {reply, s} = write(s, "outcome", payload)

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

  def handle_call({:pause, run, parts}, _, s) do
    with {:ok, progress} <- frame_progress(s, run, "batch") do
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
          {"pause", Budget.refund(progress, elapsed(s))}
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
          {:ok, _} -> {:ok, ref(s.record, s.config)}
          error -> error
        end

      {:reply, reply, s}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call({:settle, run, parts, controls}, _, s) do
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

  def handle_call({:handoff_args, run, call, target}, {owner, _}, %{owner: owner} = s),
    do: {:reply, HandoffJournal.args(s.record, run, call, target), s}

  def handle_call({:handoff, run, target, call, input}, {owner, _}, %{owner: owner} = s) do
    previous = s.record["execution"]["progress"]["runtime"]

    with true <- is_nil(run.parent_run_id),
         {:ok, frame} <- Frame.capture(run, s.config, "request"),
         {:ok, view} <- ExAgent.Tool.JSON.normalize(run.prompt),
         payload =
           worker(s, %{
             "frame" => %{frame | "permissions" => previous["permissions"]},
             "snapshot" => snapshot(run, s),
             "target" => target,
             "call_id" => call,
             "view" => view
           }),
         payload =
           if(is_nil(input), do: payload, else: Map.put(payload, "input_guardrail", input)),
         :ok <- command_capacity(s, "handoff", payload) do
      {reply, next} = write(s, "handoff", payload)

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

  # Agent Frame3 keeps no batch resolution; Frame10/11 resolve batches in handle10.
  def handle_call({:tool_resolution, _, _, _, _}, _, s), do: {:reply, :ok, s}

  def handle_call({:guardrail_failed, run, {:stream, cert}}, {owner, _}, %{owner: owner} = s) do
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

  def handle_call({:guardrail_failed, run, verdict}, {owner, _}, %{owner: owner} = s) do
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
      with {:ok, progress} <- frame_progress(s, run, "finish") do
        {reply, s} = close_failed_turn(s, run, Map.put(progress, "guardrail_terminal", terminal))
        {:reply, reply, s}
      else
        {:error, reason} -> {:reply, {:error, reason}, s}
      end
    else
      {:reply, :ok, s}
    end
  end

  def handle_call({:finish, run, output}, _, s) do
    with {:ok, progress} <- frame_progress(s, run, "finish") do
      if run.parent_run_id do
        finish_child(s, run, progress, output)
      else
        progress = Budget.refund(progress, elapsed(s))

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
          write_node(
            s,
            run,
            "finish",
            worker(s, %{
              "snapshot" => capture_snapshot(run, s, {:accepted, output}),
              "progress" => progress
            })
          )

        {:reply, ok(reply), s}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call({:child, parent, call}, _, s) do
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
          write(
            s,
            "node_checkpoint",
            worker(s, %{
              "node_id" => id,
              "snapshot" => s.record["snapshot"],
              "progress" => progress
            })
          )

        {:reply, if(match?({:ok, _}, reply), do: {:resume, s.nodes[id]}, else: reply), s}
    end
  end

  def handle_call({:attach, parent, run, call, config, options}, {owner, _}, s) do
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
         {:ok, call_hash} <- Outcome.call_hash(original_call(parent, call.tool_call_id)),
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
        "snapshot" => capture_snapshot(run, s),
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

      payload = worker(s, %{"snapshot" => s.record["snapshot"], "progress" => progress})

      case Frame.validate(runtime) do
        :ok ->
          {reply, s} = write_node(s, run, "checkpoint", payload)
          {:reply, if(match?({:ok, _}, reply), do: {:ok, run}, else: reply), s}

        error ->
          {:reply, error, s}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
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

    if FollowUps.initial_operation?(run.run_id, "start") do
      previous = s.record["snapshot"]
      snapshot = capture_snapshot(run, %{s | record: nil}, nil, previous)

      %{
        "execution" => execution_progress(execution, s.config, revision + 1),
        "snapshot" => Map.put(snapshot, "revision", revision + 1)
      }
    else
      %{"execution" => execution_progress(execution, s.config, revision)}
    end
  end

  # The new empty leaf reserves three receipts plus its input receipt. Keep the
  # completed-prefix reserve intact; payload-dependent byte checks follow mapping.
  defp step_journal_capacity(record) do
    execution = record["execution"]

    if map_size(execution["effects"]) + Retry.pending_slots(execution) < 256 and
         map_size(record["receipts"]) + Record.receipt_reserve(execution) + 4 <= 1024,
       do: :ok,
       else: {:error, :record_limit}
  end

  defp check_step_deadline(s) do
    with :ok <- ExAgent.Continuation.CompositionRestore.check_deadline(step_deadline(s)),
         do: Lease.check(s.lease)
  end

  defp retained_step_input(step, frame, s) do
    with {:ok, input} <- mapped_step_input(step, frame),
         {:ok, input} <- ExAgent.Tool.JSON.normalize(input),
         :ok <- Retention.check(input, checkpoint_limit(s), :checkpoint) do
      {:ok, input}
    else
      {:error, {:callback_failed, _, _}} = error -> error
      {:error, {:retention_limit_exceeded, _}} = error -> error
      _ -> {:error, {:callback_failed, :mapping, :invalid_json}}
    end
  end

  defp step_capacity(s) do
    if s.record["execution"]["progress"]["runtime"]["cursor"] == "empty" do
      :ok
    else
      successor_capacity(s)
    end
  end

  defp successor_capacity(s) do
    with {:ok, authority} <- ExecutionScope.authority(s.scope),
         {:ok, total} <- ExecutionScope.snapshot(s.scope) do
      limits = ExAgent.Continuation.Authority.limits_load(authority["usage"])

      ExAgent.UsageLimits.check_ledger_request(limits, total.usage, total.request_count)
    end
  end

  defp mapped_step_input(step, frame) do
    children = Enum.sort_by(step_nodes(frame), & &1["link"]["index"])
    outputs = Map.new(children, &{&1["link"]["step_id"], &1["result"]})

    if Map.has_key?(step, :input),
      do: ExAgent.Coordination.Callback.invoke(:mapping, step.input, [frame["input"], outputs]),
      else: {:ok, if(children == [], do: frame["input"], else: List.last(children)["result"])}
  end

  defp step_deadline(s) do
    Authority.minimum(s.scope.deadline, s.attempt_deadline)
  end

  defp finish_child(s, run, progress, output) do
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
      worker(s, %{
        "node_id" => run.run_id,
        "snapshot" => s.record["snapshot"],
        "progress" => candidate
      })

    capacity =
      if match?({:ok, _}, portable),
        do: command_capacity(s, operation, payload),
        else: {:error, :unrepresentable_child_result}

    case capacity do
      :ok ->
        {reply, next} = write(s, operation, payload)
        {:reply, ok(reply), next}

      {:error, reason} ->
        marker = Retention.marker(:checkpoint, Retention.bytes(output), checkpoint_limit(s))
        omitted = put_in(base, ["runtime", "children", run.run_id, "result_omitted"], marker)
        {reply, next} = write(s, operation, %{payload | "progress" => omitted})
        {:reply, if(match?({:ok, _}, reply), do: {:error, reason}, else: reply), next}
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
        case delegation_outcome(s, run, part, id, "final") do
          {:reply, :ok, next} -> {:ok, next}
          {:reply, {:error, reason}, next} -> {:error, reason, next}
        end
    end
  end

  defp attach_step(s, run, options, step, input, scope) do
    with run = %{
           run
           | execution_scope: scope,
             namespace: s.config.store.namespace,
             parent_run_id: s.scope.run_id,
             root_run_id: s.scope.root_run_id,
             continuation: self(),
             continuation_version: s.record["execution"]["progress"]["runtime"]["frame_version"],
             attempt_id: s.record["execution"]["attempt_id"]
         },
         config =
           Map.merge(s.config, Map.take(step, [:definition, :policy, :model_ref, :model_codec])),
         {:ok, frame} <- Frame.capture(run, config, "request"),
         {:ok, authority} <- ExecutionScope.authority(scope),
         {:ok, _} <- ExecutionScope.export_tree(s.scope) do
      child = %{
        "parent_run_id" => s.scope.run_id,
        "link" => %{
          "kind" => "step",
          "step_id" => step.id,
          "index" => s.step_ticket.index,
          "input" => input
        },
        "definition" => step.definition,
        "policy" => step.policy,
        "model_ref" => step.model_ref,
        "output_ref" => step.output_ref,
        "frame" => frame,
        "snapshot" => capture_snapshot(run, s),
        "status" => "running",
        "result" => nil,
        "result_omitted" => nil
      }

      payload =
        worker10(s, %{
          "node_id" => run.run_id,
          "node" => Map.put(child, "error", nil),
          "authority" => Map.delete(authority, "usage")
        })

      case command_capacity(s, "step_input", payload) do
        :ok ->
          Process.demonitor(s.step_ticket.monitor, [:flush])

          s = %{
            s
            | nodes:
                Map.put(s.nodes, run.run_id, %{state: run, config: config, options: options}),
              step_ticket: nil
          }

          {reply, s} = write(s, "step_input", payload)

          reply =
            case reply do
              {:ok, %{replayed: false}} -> {:ok, run}
              {:ok, _} -> {:error, :stale_receipt}
              error -> error
            end

          {:reply, reply, s}

        error ->
          Process.demonitor(s.step_ticket.monitor, [:flush])
          {:reply, error, %{s | step_ticket: nil}}
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_composition_step}, s}
    end
  end

  defp settle_tool_part(s, run, part, control, cert) do
    effect_id = Retry.active_id(s.record["execution"], effect_id(run, "tool", part.tool_call_id))
    previous = s.record["execution"]["effects"][effect_id]

    {:ok, scope} =
      Frame.export_scope(s.scope, s.record["execution"]["progress"]["runtime"])

    frame =
      s.record["execution"]["progress"]["runtime"]
      |> Frame.put_outcome(run.run_id, part)
      |> Frame.with_scope(scope)

    progress = Map.put(s.record["execution"]["progress"], "runtime", frame)

    payload =
      worker(s, %{
        "effect_id" => effect_id,
        "snapshot" => snapshot(run, s),
        "progress" => progress
      })

    result =
      case previous do
        nil ->
          if Retry.incoming(s.record["execution"], effect_id) do
            {{:error, :retry_not_dispatched}, s}
          else
            call = original_call(run, part.tool_call_id)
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

            case tool_command_capacity(s, "resolve_call", resolved_payload) do
              {:ok, reserved} -> write(reserved, "resolve_call", resolved_payload)
              {:error, reason} -> {{:error, reason}, s}
            end
          end

        %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "raw"} = data}} ->
          {:ok, outcome} = Outcome.new(part, "final", data["raw_hash"])
          outcome = outcome |> Outcome.with_control(control) |> Outcome.with_guardrail(cert)
          final_payload = Map.put(payload, "outcome", outcome)

          case tool_command_capacity(s, "finalize_call", final_payload) do
            {:ok, s} ->
              write(s, "finalize_call", final_payload)

            {:error, reason} ->
              retained = %{
                part
                | content: nil,
                  payload_omitted:
                    Retention.marker(:checkpoint, Retention.bytes(part), checkpoint_limit(s))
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
                case tool_command_capacity(s, "finalize_call", retained_payload) do
                  {:ok, reserved} -> write(reserved, "finalize_call", retained_payload)
                  {:error, reason} -> {{:error, reason}, s}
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

  defp guardrail_settlement(s, run, part, control) do
    cert = s.guardrail_checks[{run.run_id, run.model_request_id, part.tool_call_id}]
    frame = Frame.node(s.record["execution"]["progress"]["runtime"], run.run_id)
    data = frame3_effect(s.record, frame, part.tool_call_id)["outcome"]["data"]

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

  defp node_config(s, id), do: if(id == s.scope.run_id, do: s.config, else: s.nodes[id].config)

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
             {:ok, progress} <- frame_progress(s, run, "batch"),
             {:ok, next} <-
               begin_effect(s, id, intent, %{
                 "snapshot" => snapshot(run, s),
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

  defp tool_retry_allowed(tool, %{"retry_version" => 2}) do
    if MCPInput.tool?(tool), do: :ok, else: {:error, :retry_payload_changed}
  end

  defp tool_retry_allowed(%{effect: :read}, %{"accept_duplicate_risk" => false}), do: :ok

  defp tool_retry_allowed(_, %{"accept_duplicate_risk" => false}),
    do: {:error, :retry_payload_changed}

  defp tool_retry_allowed(%{takes_ctx: true, execution_binding: binding}, _) do
    if ExAgent.Sandbox.Binding.effect?(binding), do: {:error, :invalid_effect_retry}, else: :ok
  end

  defp tool_retry_allowed(_, _), do: {:error, :retry_tool_context_required}

  defp delegation_outcome(s, run, part, id, phase) do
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
          write(
            s,
            "delegation_outcome",
            worker(s, %{
              "node_id" => id,
              "snapshot" => s.record["snapshot"],
              "progress" => progress
            })
          )

        {:reply, ok(reply), s}
    end
  end

  defp original_call(run, id) do
    run.messages
    |> List.last()
    |> Message.Response.tool_calls()
    |> Enum.find(&(&1.tool_call_id == id))
  end

  defp step_nodes(frame),
    do: frame["children"] |> Map.values() |> Enum.filter(&(&1["link"]["kind"] == "step"))

  defp root10(s), do: s.record["execution"]["progress"]["runtime"]

  defp target10(run, id \\ nil),
    do:
      Map.merge(
        %{"run_id" => run.run_id, "request_id" => run.model_request_id},
        if(id, do: %{"call_id" => id}, else: %{})
      )

  defp worker10(s, data), do: worker(s, Map.put(data, "epoch", root10(s)["frontier"]["epoch"]))

  defp with_pause_trace(data, nil), do: data
  defp with_pause_trace(data, ids), do: Map.put(data, "pause_trace", ids)

  defp write_pause_node(s, run, operation, progress) do
    data = %{"snapshot" => snapshot(run, s), "progress" => progress}

    data =
      if operation == "pause",
        do: with_pause_trace(data, OpenTelemetry.pause_trace(run.trace_context)),
        else: data

    write_node(s, run, operation, worker(s, data))
  end

  defp write_pause10(s) do
    data = with_pause_trace(%{"elapsed_ms" => elapsed(s)}, s.pause_trace)
    write10(s, "pause", data)
  end

  defp write10(s, operation, data) do
    payload = worker10(s, data)

    with :ok <- command_capacity(s, operation, payload) do
      {reply, next} = write(s, operation, payload)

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

  defp handle10({:model_begin, run}, _, s) do
    with :ok <- OutputResolution.preflight(run),
         :ok <- request_binding10(run, s),
         :ok <- admit_request(run),
         root = root10(s),
         {:ok, data} <-
           RequestData.capture(
             run,
             Frame.node(root, run.run_id),
             node_config(s, run.run_id),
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

  defp handle10({:model_done, run, response_json}, _, s) do
    with {:ok, frame} <- Frame.capture(run, node_config(s, run.run_id), "response") do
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

  defp handle10({:batch, run}, _, s) do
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

  defp handle10({:limits10, run}, _, s) do
    batch =
      root10(s)["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    {:reply, batch["limits"], s}
  end

  defp handle10({:call10, run, id}, _, s) do
    batch =
      root10(s)["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    reviewed = Frame.reviewed_args10(s.record, run.run_id, run.model_request_id, id)
    {:reply, {:ok, Map.put(batch["calls"][id], :reviewed_args, reviewed)}, s}
  end

  defp handle10({:admit, run, call, tool, nil, nil, reserved?}, _, s) do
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

            error = stub_admission_error(run, tool) ->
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

  defp handle10({:phase10, run, id, operation, data}, _, s) do
    {reply, next} = write10(s, operation, Map.merge(target10(run, id), data))
    {:reply, reply, next}
  end

  defp handle10({:consume10, run, operation}, _, s) do
    {reply, next} = write10(s, operation, target10(run))
    {:reply, reply, next}
  end

  defp handle10({:settle, _, parts, _}, _, s), do: {:reply, {:ok, parts}, s}

  defp handle10({:tool_resolution, run, parts, _, error}, _, s) do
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

  defp handle10({:output_resolution, run, decision, parts, output}, _, s) do
    with {:ok, entry} <- OutputResolution.new(run, decision, parts, output, checkpoint_limit(s)) do
      {reply, next} = write10(s, "output_resolution", Map.put(target10(run), "resolution", entry))
      {:reply, reply, next}
    else
      error -> {:reply, error, s}
    end
  end

  defp handle10({:reject_output, run, call, parts, reason}, {owner, _}, s) do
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
             checkpoint_limit(s)
           ) do
      {reply, next} = write10(s, "output_resolution", Map.put(target10(run), "resolution", entry))
      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_continuation_worker}, s}
    end
  end

  defp handle10({:finish, run, _output}, _, s) do
    step? = root10(s)["children"][run.run_id]["link"]["kind"] == "step"

    data =
      Map.merge(
        %{"node_id" => run.run_id},
        if(step?, do: %{"elapsed_ms" => elapsed(s)}, else: %{})
      )

    {reply, next} = write10(s, if(step?, do: "step_output", else: "node_complete"), data)
    {:reply, reply, next}
  end

  defp handle10({:reject_request, attempt, run_id, reason}, {owner, _}, s) do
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

  defp handle10(:failed, from, s), do: failed10(from, s)

  defp handle10({:pause, run, _parts}, _, s) do
    {reply, next} =
      if drained10(s, run.run_id) == :ok,
        do: write10(s, "node_suspend", %{"node_id" => run.run_id}),
        else: {{:error, :continuation_workers_not_quiescent}, s}

    {reply, next} =
      if reply == :ok and root10(s)["children"][run.run_id]["link"]["kind"] == "step" and
           next.workers == %{} and root10(s)["frame_version"] == 10,
         do: write_pause10(next),
         else: {reply, next}

    {:reply, if(reply == :ok, do: {:ok, ref(next.record, next.config)}, else: reply), next}
  end

  defp handle10({:child, parent, call}, _, s) do
    case Frame.child_for(root10(s), parent.run_id, parent.model_request_id, call.tool_call_id) do
      nil -> {:reply, nil, s}
      {_, %{"status" => "completed", "result" => value}} -> {:reply, {:completed, value}, s}
      {id, _} -> {:reply, {:resume, s.nodes[id]}, s}
    end
  end

  defp handle10({:attach, parent, run, call, config, options}, {owner, _}, s) do
    with {:ok, run, options} <- restrict_node10(s, parent.run_id, run, options),
         {:ok, scope} <-
           join_run(parent.execution_scope, run, options, owner),
         run = %{
           run
           | execution_scope: scope,
             parent_run_id: parent.run_id,
             root_run_id: parent.root_run_id,
             continuation: self(),
             continuation_version: root10(s)["frame_version"],
             attempt_id: s.record["execution"]["attempt_id"]
         },
         {:ok, frame} <- capture_new_delegate(run, config, parent.execution_scope),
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
        "snapshot" => capture_snapshot(run, s),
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

  defp handle10(_, _, s), do: {:reply, {:error, :unsupported_operation}, s}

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

        with :ok <- tool_retry_allowed(tool, plan),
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
      {reply, next} = write10(s, "finish", %{"elapsed_ms" => elapsed(s)})
      {:reply, reply, next}
    else
      # No error string authorizes a terminal write. Ambiguous effects/control
      # retain their exact checkpoint for explicit administrative recovery.
      {:reply, :ok, s}
    end
  end

  defp failed10(_, s), do: {:reply, :ok, s}

  defp stub_admission_error(run, tool) do
    unless HandoffJournal.target(run, tool.name) do
      case ExAgent.Testing.admit(run.execution_scope.fixture, tool, true) do
        :ok -> nil
        error -> error
      end
    end
  end

  defp admit_request(run) do
    case ExecutionScope.admit_request(run.execution_scope, run.model_request_id, run.model) do
      :ok -> :ok
      {:error, reason} -> {:request_refused, reason}
    end
  end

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
         drained10(s, run_id) == :ok do
      payload =
        if root["frame_version"] == 10 and s.workers == %{},
          do: Map.put(payload, "elapsed_ms", elapsed(s)),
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

  defp capture_new_delegate(run, config, parent_scope) do
    case Frame.capture(run, config, "request") do
      {:error, _} = error ->
        with :ok <- ExecutionScope.discard_empty_child(parent_scope, run.execution_scope),
             do: error

      {:ok, _} = captured ->
        captured
    end
  end

  defp join_run(parent, run, options, owner) do
    options =
      options
      |> Keyword.put(:rate_limiter, run.agent.rate_limiter)
      |> Keyword.put(:spend_budget, run.agent.spend_budget)

    ExecutionScope.join_for(parent, run.run_id, run.model, options, owner)
  end

  defp restrict_node10(s, parent_id, run, options) do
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

  defp drained10(s, id) do
    own = Enum.filter(s.workers, fn {{_, run, _, _, _}, _} -> worker_in_node?(s, id, run) end)

    cond do
      own == [] -> :ok
      Enum.any?(own, fn {_, w} -> w.down end) -> {:error, :unconfirmed_continuation_worker}
      true -> :waiting
    end
  end

  defp worker_in_node?(_s, id, id), do: true

  defp worker_in_node?(s, "branch:" <> branch, run),
    do: Frame.branch_id11(root10(s), run) == branch

  defp worker_in_node?(_, _, _), do: false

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
    case Frame.outcome(node, id) do
      %Message.Part.ToolReturn{} = part ->
        effect = frame3_effect(record, node, id)

        delegation =
          Frame.child_for(
            record["execution"]["progress"]["runtime"],
            node["run_id"],
            node["model_request_id"],
            id
          )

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
        retry_args(record, node, id)

      other ->
        other
    end
  end

  defp retry_args(record, %{"run_id" => run, "model_request_id" => request}, call) do
    execution = record["execution"]
    id = Retry.active_id(execution, ToolEvidence.effect_id(run, request, call))

    with %{"original_effect_id" => original} = plan <- Retry.incoming(execution, id),
         nil <- execution["effects"][id] do
      effect = execution["effects"][original]
      dispatched_args = effect["intent"]["payload"]["args"]

      case plan do
        %{"retry_version" => 2, "input_responses" => responses} ->
          {:retry, dispatched_args, MCPInput.resume(effect["outcome"]["data"]["meta"], responses)}

        %{"accept_duplicate_risk" => false} ->
          approval = "approval-" <> elem(Record.digest([run, request, "approval", call]), 1)
          reviewed = execution["progress"]["approvals"][approval]
          {:retry, reviewed["args"] || dispatched_args, nil}

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp retry_args(_, _, _), do: nil

  defp frame3_effect(%{"record_version" => 1} = record, %{"frame_version" => 3} = node, id) do
    {:ok, digest} = Record.digest([node["run_id"], node["model_request_id"], "tool", id])
    record["execution"]["effects"][Retry.active_id(record["execution"], "tool-" <> digest)]
  end

  defp frame3_effect(_, _, _), do: nil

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

  defp reviewer_denied10?(record, run, call_id, binding) do
    approval =
      get_in(record, [
        "execution",
        "progress",
        "approvals",
        effect_id(run, "approval", call_id)
      ])

    Approval.denied?(approval) and
      Map.take(approval, ~w(tool_name args schema_hash)) ===
        Map.take(binding || %{}, ~w(tool_name args schema_hash))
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

  defp write_claim(s, nil, payload), do: write(s, "claim", payload)

  defp write_claim(s, reference, payload) do
    write(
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

  defp renew_lease(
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

            if reason in [:stale_owner, :conflict], do: observe_cancellation(s), else: s
        end
    end
  end

  defp renew_lease(s, _advance_ms), do: s

  defp checkpoint(s, run, cursor) do
    with {:ok, progress} <- frame_progress(s, run, cursor) do
      payload = worker(s, %{"snapshot" => snapshot(run, s), "progress" => progress})

      case write_node(s, run, "checkpoint", payload) do
        {{:ok, _}, s} -> {:ok, s}
        {{:error, reason}, s} -> {:error, reason, s}
      end
    else
      {:error, reason} -> {:error, reason, s}
    end
  end

  defp close_failed_turn(s, run, progress) do
    progress = Budget.refund(progress, elapsed(s))
    history = Enum.take(ExAgent.Run.Handoff.messages(run), ExAgent.Run.Handoff.origin_index(run))
    snapshot = capture_snapshot(%{run | messages: history, handoff_history: nil}, s)
    {reply, s} = write(s, "finish", worker(s, %{"snapshot" => snapshot, "progress" => progress}))
    {ok(reply), s}
  end

  defp frame_progress(s, run, cursor) do
    runtime = s.record["execution"]["progress"]["runtime"]
    previous = Frame.node(runtime, run.run_id)

    previous_tools =
      if previous["model_request_id"] == run.model_request_id or run.continuation_retry,
        do: previous["selected_tools"],
        else: %{}

    with :ok <- HandoffJournal.check_model(run, run.model),
         {:ok, frame} <-
           Frame.capture(
             run,
             node_config(s, run.run_id),
             cursor,
             Map.get(runtime, "children", %{}),
             previous_tools
           ),
         :ok <- same_binding(previous, frame) do
      frame = Map.put(frame, "permissions", previous["permissions"])

      frame =
        if cursor == "batch" and previous["model_request_id"] == frame["model_request_id"],
          do: Map.put(frame, "outcomes", previous["outcomes"]),
          else: frame

      runtime = Frame.put_node(runtime, run.run_id, frame)

      runtime =
        if run.parent_run_id,
          do: put_in(runtime, ["children", run.run_id, "snapshot"], capture_snapshot(run, s)),
          else: runtime

      with {:ok, scope} <- ExecutionScope.export_tree(s.scope) do
        {:ok,
         Map.put(s.record["execution"]["progress"], "runtime", Frame.with_scope(runtime, scope))}
      end
    end
  end

  defp same_binding(previous, current) do
    if ExAgent.Model.binding_match?(Map.get(previous, "model_binding"), current["model_binding"]),
      do: :ok,
      else: {:error, :continuation_model_binding_changed}
  end

  defp begin_effect(s, effect_id, intent, frame_payload \\ %{}) do
    payload = worker(s, Map.merge(%{"effect_id" => effect_id, "intent" => intent}, frame_payload))
    command = Checkpoint.runtime_command(s.record["record_id"], "begin_effect", payload)

    key = {s.config.store.namespace, :agent, s.config.id}
    # Sizing is a projection of the last record. The Store validates time
    # again at the actual CAS before any external effect.
    now = s.record["updated_at"]

    {command, capacity} =
      fit_accepted_rows(
        command,
        &OutcomeReservation.check(s.record, &1, key, checkpoint_limit(s), now)
      )

    with :ok <- capacity do
      case write_command(s, s.record["revision"], command) do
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

  defp write(s, operation, payload),
    do: write(s, s.record["revision"], operation, payload, s.record["record_id"])

  defp write_node(s, %{parent_run_id: parent, run_id: id}, "checkpoint", payload)
       when not is_nil(parent),
       do: write(s, "node_checkpoint", Map.put(payload, "node_id", id))

  defp write_node(s, _, operation, payload), do: write(s, operation, payload)

  defp write(s, expected, operation, payload, lifetime) do
    command = Checkpoint.runtime_command(lifetime, operation, payload)

    command =
      if Map.has_key?(payload, "pause_trace") or
           match?(%{"snapshot" => %{"accepted_rows" => [_ | _]}}, payload) do
        {fitted, _} = fit_checkpoint_data(command, &check_command_capacity(s, expected, &1))
        fitted
      else
        command
      end

    write_command(s, expected, command)
  end

  defp write_command(s, expected, command) do
    with :ok <- writable_lease(s, command["operation"]) do
      persist_command(s, expected, command)
    else
      {:error, _} = error -> {error, s}
    end
  end

  defp writable_lease(s, operation) do
    case Lease.check(s.lease) do
      {:error, :deadline_exceeded} when operation == "job_refuse_request" -> :ok
      result -> result
    end
  end

  defp persist_command(s, expected, command) do
    # A dirty command is bounded before being retained; an oversized future
    # outcome leaves its previously committed intent unresolved, never replayable.
    if Retention.bytes(token(s.config, expected, command)) > checkpoint_limit(s) or
         byte_size(Jason.encode!(command)) > Record.max_bytes() do
      {{:error, :continuation_frame_limit}, s}
    else
      {reply, checkpoint} = Checkpoint.write(s.checkpoint, expected, command)
      s = %{s | checkpoint: checkpoint}

      case reply do
        {:ok, %{record: record}} ->
          {reply, %{s | record: record}}

        {:error, :follow_up_not_pending} ->
          {reply, %{s | checkpoint: %{checkpoint | pending: nil, error: nil}}}

        {:error, :lease_expired} ->
          reason =
            case Lease.check(s.lease) do
              {:error, :deadline_exceeded} -> :deadline_exceeded
              _ -> :continuation_lease_expired
            end

          {{:error, reason}, %{s | checkpoint: %{checkpoint | pending: nil}}}

        {:error, reason} ->
          s = if reason in [:conflict, :stale_owner], do: observe_cancellation(s), else: s

          if s.record["execution"]["state"] == "cancelled",
            do: {{:error, :cancelled}, s},
            else: {{:error, {:continuation_checkpoint_failed, Retention.reason(reason)}}, s}
      end
    end
  end

  # A failed CAS can be superseded by an operator's confirmed cancellation of
  # this run. Discard the rejected command only after checking the close receipt.
  defp observe_cancellation(
         %{
           record: %{
             "record_id" => id,
             "revision" => previous,
             "execution" => %{"run_id" => run, "state" => "claimed"}
           },
           checkpoint: %{error: error}
         } = s
       )
       when error in [nil, :conflict, :stale_owner] do
    # An invalid acknowledgment or an unresolved persistence failure still
    # needs its exact retry token, even if a later read finds a terminal run.
    with {:ok, %{"record_id" => ^id} = record} <-
           Store.load_record(s.config.store, :agent, s.config.id),
         {^run, "cancelled", revision} when revision > previous <-
           Record.cancellation_evidence(record) do
      %{s | record: record, checkpoint: %{s.checkpoint | pending: nil, error: nil}}
    else
      _ -> s
    end
  end

  defp observe_cancellation(s), do: s

  defp tool_command_capacity(s, operation, payload) do
    with :ok <- command_capacity(s, operation, payload), do: {:ok, s}
  end

  defp outcome_capacity(s, payload) do
    command_capacity(s, "outcome", payload)
  end

  defp command_capacity(s, operation, payload) do
    candidate = Checkpoint.runtime_command(s.record["record_id"], operation, payload)

    {_, result} =
      fit_checkpoint_data(candidate, &check_command_capacity(s, s.record["revision"], &1))

    result
  end

  defp check_command_capacity(s, expected, candidate) do
    with :ok <- Lease.check(s.lease),
         :ok <-
           Retention.check(
             token(s.config, expected, candidate),
             checkpoint_limit(s),
             :checkpoint
           ),
         {:ok, _} <-
           Transition.apply(
             s.record,
             {s.config.store.namespace, :agent, s.config.id},
             expected,
             candidate,
             s.record["updated_at"]
           ) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Resolve sizing failures for optional data before CAS so retries reuse the
  # exact dispatched payload.
  defp fit_checkpoint_data(%{"payload" => %{"pause_trace" => _} = payload} = command, check) do
    result = check.(command)

    if projection_capacity_error?(result, command),
      do: fit_accepted_rows(%{command | "payload" => Map.delete(payload, "pause_trace")}, check),
      else: {command, result}
  end

  defp fit_checkpoint_data(command, check), do: fit_accepted_rows(command, check)

  defp fit_accepted_rows(command, check) do
    result = check.(command)

    case command do
      %{"payload" => %{"snapshot" => %{"accepted_rows" => [_ | _]} = snapshot}} ->
        if projection_capacity_error?(result, command) do
          command =
            put_in(command, ["payload", "snapshot"], Map.delete(snapshot, "accepted_rows"))

          {command, check.(command)}
        else
          {command, result}
        end

      _ ->
        {command, result}
    end
  end

  defp projection_capacity_error?({:error, :record_limit}, _), do: true

  defp projection_capacity_error?(
         {:error, {:retention_limit_exceeded, %{boundary: :checkpoint}}},
         _
       ),
       do: true

  defp projection_capacity_error?({:error, :invalid_command}, command),
    do: byte_size(Jason.encode!(command)) > Record.max_bytes()

  defp projection_capacity_error?(_, _), do: false

  defp model_without_frame(s, run, reason) do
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
    response = List.last(run.messages)
    omitted = Retention.omit_response(response, checkpoint_limit(s), :checkpoint)
    captured = capture_snapshot(%{run | messages: previous ++ [omitted], handoff_history: nil}, s)

    {snapshot, progress} =
      if run.parent_run_id,
        do:
          {s.record["snapshot"],
           put_in(progress, ["runtime", "children", run.run_id, "snapshot"], captured)},
        else: {captured, progress}

    payload =
      worker(s, %{
        "effect_id" => effect_id(run, "model", run.model_request_id),
        "outcome" =>
          Outcome.model(omitted, Frame.node(progress["runtime"], run.run_id)["model_data"], false),
        "snapshot" => snapshot,
        "progress" => progress
      })

    {reply, s} = write(s, "outcome", payload)

    {:reply,
     case(reply,
       do: (
         {:ok, _} -> {:error, reason}
         error -> error
       )
     ), s}
  end

  defp checkpoint_limit(s), do: Map.get(s.config, :max_checkpoint_bytes, Record.max_bytes())

  defp token(config, expected, command),
    do: Checkpoint.token(config.store.namespace, config.id, expected, command)

  defp create_root(s, run, execution, seed) do
    execution = execution_progress(execution, s.config, if(seed, do: seed.revision, else: 0))

    snapshot =
      if seed do
        # The root has not dispatched yet. Keep the reviewed prefix rows
        # alongside the new input, before any model request is committed.
        data = Record.snapshot_data(seed)
        snapshot = capture_snapshot(run, s, nil, data)
        Map.put(snapshot, "revision", seed.revision)
      else
        snapshot(run, s)
      end

    payload =
      %{"snapshot" => snapshot, "execution" => execution}
      |> ExAgent.Server.Fork.seed_payload(s.config[:snapshot_fence])

    write(s, :absent, "create", payload, id("record"))
  end

  defp snapshot(run, s) do
    if run.parent_run_id, do: s.record["snapshot"], else: capture_snapshot(run, s)
  end

  defp capture_snapshot(run, s, terminal \\ nil, seed \\ nil) do
    progress = if s.record, do: s.record["execution"]["progress"], else: %{}

    base =
      case progress["conversation_usage"] do
        nil -> s.config[:snapshot_base_usage]
        data -> Usage.from_map!(data)
      end

    usage =
      case ExecutionScope.snapshot(run.execution_scope) do
        {:ok, totals} -> totals.usage
        _ -> run.usage
      end

    usage = if base && is_nil(run.parent_run_id), do: Usage.add(base, usage), else: usage
    {usage, _} = Retention.usage(usage)

    history = ExAgent.Run.Handoff.messages(run)
    saved = if s.record && is_nil(run.parent_run_id), do: s.record["snapshot"], else: seed

    guarded =
      if match?(%{"output_guarded" => true}, saved) or
           not is_nil(run.continuation_guardrail_policy) or
           (is_nil(run.parent_run_id) and
              AcceptedRows.guarded_definition?(ExAgent.Run.Handoff.agent(run))) do
        true
      else
        s.config[:snapshot_output_guarded] || false
      end

    rows = accepted_rows(saved, history, run, s.config, terminal, guarded)

    Snapshot.new(
      agent_id: s.config.id,
      history: history,
      usage: usage,
      revision: Map.get(progress, "snapshot_revision_base", 0) + run.run_step,
      metadata: Map.get(s.config, :snapshot_metadata, %{}),
      output_guarded: guarded,
      accepted_rows: if(rows != [], do: rows)
    )
    |> Record.snapshot_data()
  end

  defp accepted_rows(saved, history, run, config, terminal, true) do
    limit = config[:snapshot_history_limit] || ExAgent.Run.Handoff.history_limit(run)
    rows = if saved, do: saved["accepted_rows"] || [], else: []
    rows = AcceptedRows.matching(rows, saved && saved["message_history"], history)

    case terminal do
      {:accepted, output} ->
        result = %{retention: %{max_payload_bytes: run.max_payload_bytes}}
        AcceptedRows.add(rows, length(history) - 1, output, result, limit)

      nil ->
        AcceptedRows.trim(rows, limit)
    end
  end

  defp accepted_rows(_, _, _, _, _, _), do: []

  defp worker(s, payload),
    do: Map.merge(Map.take(s.record["execution"], ~w(owner_id attempt_id fence)), payload)

  defp elapsed(s), do: max(System.monotonic_time(:millisecond) - s.started_at, 0)
  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  defp effect_id(run, kind, call) do
    {:ok, digest} = Record.digest([run.run_id, run.model_request_id, kind, call])
    kind <> "-" <> digest
  end

  defp id(prefix),
    do: prefix <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp fenced_record(config) do
    result = Store.load_record(config.store, :agent, config.id)

    case result do
      {:ok, record} ->
        with :ok <- check_fence(config, record), do: result

      {:error, :not_found} ->
        with :ok <- check_fence(config, nil), do: result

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

  defp ref(nil, _), do: nil
  defp ref(record, config), do: Record.runtime_reference(record, config.id)
end
