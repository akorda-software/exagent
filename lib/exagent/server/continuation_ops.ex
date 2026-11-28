defmodule ExAgent.Server.ContinuationOps do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{Catalog, Event, Store}
  alias ExAgent.Continuation.{Checkpoint, Record, RunHeader, ToolEvidence, Transition}
  alias ExAgent.Continuation.Frame.Tree
  alias ExAgent.Message.Usage

  alias ExAgent.Server.{
    Cancellation,
    EventStream,
    Fork,
    HistoryPage,
    Lifecycle,
    Persistence,
    Queue,
    Request,
    Snapshot,
    Turn
  }

  def register_writer(
        %{current: %{run_id: run_id, owner_token: token} = current} = state,
        run_id,
        token,
        writer
      )
      when is_pid(writer) do
    if is_nil(current.writer) or current.writer == writer,
      do: {:reply, :ok, %{state | current: %{current | writer: writer}}},
      else: {:reply, :stale, state}
  end

  def register_writer(state, _run_id, _token, _writer), do: {:reply, :stale, state}

  def get(%{continuation_config: nil} = state, _opts),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def get(state, opts),
    do: {:reply, ExAgent.Continuation.get(state.store, state.agent_id, opts), state}

  def pending(%{continuation_config: nil} = state),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def pending(state),
    do: {:reply, ExAgent.Continuation.pending(state.store, state.agent_id), state}

  def administer(%{continuation_config: nil} = state, {operation, _, _, _})
      when operation in [:decide, :supply_result],
      do: {:reply, {:error, :continuation_not_configured}, state}

  def administer(%{continuation_checkpoint: token} = state, {operation, _, _, _})
      when operation in [:decide, :supply_result] and not is_nil(token),
      do: {:reply, {:error, :checkpoint_pending}, state}

  def administer(state, {:decide, target, decision, opts}) do
    internal = Keyword.put(opts, :diagnostics, true)

    result =
      with :ok <- own_item(state, target) do
        case target do
          :run ->
            ExAgent.Continuation.decide(state.store, state.agent_id, decision, internal)

          request ->
            internal =
              if state.catalog do
                internal
                |> Keyword.delete(:tool)
                |> Keyword.put(:catalog, state.catalog)
              else
                internal
              end

            decide_approval(state.store, request, decision, internal)
        end
      end

    administered(state, result, opts, fn record ->
      {:approval_decided, decided_payload(record, target, decision)}
    end)
  end

  def administer(state, {:supply_result, call, supplied, opts}) do
    internal = Keyword.put(opts, :diagnostics, true)

    result =
      with :ok <- own_item(state, call),
           do: ExAgent.Continuation.supply_result(state.store, call, supplied, internal)

    administered(state, result, opts, fn record ->
      execution = record["execution"]
      intent = execution["effects"][call.deferral_id]["intent"]
      {run_id, call_ref} = ToolEvidence.effect_call_identity(execution, call.deferral_id, intent)

      {:deferred_result_supplied,
       %{
         deferral_id: call.deferral_id,
         call_ref: call_ref,
         tool: intent["payload"]["tool_name"],
         status: elem(supplied, 0)
       }
       |> Tree.put_delegation_path(execution, run_id)}
    end)
  end

  # The item is checked against this Server before any Store IO.
  defp own_item(_state, :run), do: :ok

  defp own_item(state, %module{id: id, namespace: namespace})
       when module in [ExAgent.Continuation.ApprovalRequest, ExAgent.Continuation.DeferredCall] do
    if id == state.agent_id and namespace == state.store.namespace,
      do: :ok,
      else: {:error, :stale_request}
  end

  defp own_item(_state, _), do: {:error, :stale_request}

  defp decide_approval(store, request, decision, opts) do
    ExAgent.Continuation.decide(store, request, decision, opts)
  rescue
    error in ArgumentError -> {:invalid, error}
  end

  defp administered(state, result, opts, event) do
    case result do
      {:ok, %{record: record, replayed: replayed} = reply} ->
        state = state_from_record(state, record)

        state =
          if replayed do
            state
          else
            {type, payload} = event.(record)

            request = %{
              run_id: record["execution"]["run_id"],
              request_id: record["execution"]["request_id"]
            }

            payload = Event.payload(type, Map.put(payload, :continuation, reply.continuation))
            state = EventStream.broadcast(state, type, request, payload)

            case reply.receipt do
              %{"operation" => "supply_result", "state" => "cancelled", "revision" => revision} ->
                Cancellation.publish_cancellation(
                  state,
                  record,
                  {request.run_id, "cancelled", revision}
                )

              _ ->
                state
            end
          end

        reply =
          if opts[:diagnostics] == true, do: reply, else: Map.drop(reply, [:record, :receipt])

        {:reply, {:ok, reply}, Queue.drain(state)}

      other ->
        {:reply, other, Queue.drain(state)}
    end
  end

  defp decided_payload(_record, :run, decision),
    do: %{action: decision, approval_id: nil, call_ref: nil, tool: nil}

  defp decided_payload(record, request, decision) do
    execution = record["execution"]
    stored = get_in(execution, ["progress", "approvals", request.approval_id])

    action =
      case {decision, stored} do
        {:cancel, _} -> :cancel
        {_, %{"decision" => %{"action" => "approve", "args" => _}}} -> :edit
        {_, %{"decision" => %{"action" => "deny"}}} -> :deny
        _ -> :approve
      end

    %{
      action: action,
      approval_id: request.approval_id,
      call_ref: ToolEvidence.approval_call_ref(execution, stored),
      tool: stored["tool_name"]
    }
    |> Tree.put_delegation_path(execution, stored["run_id"])
  end

  def resume(%{continuation_config: nil} = state, _reference, _opts, _from),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def resume(%{agent_id: own_id} = state, %{id: id}, _opts, _from) when id != own_id,
    do: {:reply, {:error, :continuation_conflict}, state}

  def resume(state, reference, opts, from) do
    case prepare_resume(state, reference, opts) do
      {:ok, state, opts, run} ->
        # The journal and its validation buffers are no longer needed once
        # admission has produced the run options.
        :erlang.garbage_collect()
        {:noreply, Turn.start(state, nil, opts, {:call, from}, run)}

      {:error, :superseded} ->
        Lifecycle.stop_superseded(state)

      {:error, _} = error ->
        {:reply, error, state}

      {:reply, _, _} = reply ->
        reply
    end
  end

  defp prepare_resume(state, reference, opts) do
    with {:ok, record, state} <- resumable_record(state, reference, opts) do
      prepare_owned_resume(state, record, reference, opts)
    end
  end

  defp resumable_record(%{continuation_checkpoint: nil} = state, reference, opts) do
    with :ok <- Request.approve_admission(state, opts), do: fenced_record(state, reference)
  end

  defp resumable_record(
         %{
           current: nil,
           continuation_abort: nil,
           continuation_checkpoint: %{
             "expected_revision" => expected,
             "command" =>
               %{
                 "actor_id" => "exagent-runtime",
                 "record_id" => lifetime,
                 "operation" => operation
               } = command
           }
         } = state,
         %{record_id: lifetime} = reference,
         opts
       )
       when operation in ["create", "start", "claim"] do
    with :ok <- Request.approve_admission(state, opts),
         {:ok, record} <- Record.load_resume_record(state.store, state.agent_id, reference),
         %{"state" => "ready"} = execution <- record["execution"],
         false <- Record.unresolved?(execution),
         true <- confirmed_admission?(state, record, expected, command) do
      adopt_ready(state, record)
    else
      {:error, _} = error -> error
      _ -> {:error, :checkpoint_pending}
    end
  end

  # Recovery can advance a journal while the owner is holding a failed Writer
  # command. A newer ready revision with a retired fence proves that the old
  # command cannot still mutate the journal. Reset and abort keep their exact
  # retry because they do not belong to a revoked Writer attempt.
  defp resumable_record(
         %{
           current: nil,
           continuation_abort: nil,
           continuation_reference: %{run_id: run, attempt_id: attempt},
           continuation_checkpoint: %{
             "expected_revision" => expected,
             "command" => %{
               "actor_id" => "exagent-runtime",
               "record_id" => lifetime,
               "payload" => %{"attempt_id" => attempt, "fence" => fence}
             }
           }
         } = state,
         %{record_id: lifetime, run_id: run, revision: revision} = reference,
         opts
       )
       when is_binary(attempt) and is_integer(expected) and revision > expected do
    with :ok <- Request.approve_admission(state, opts),
         {:ok, record} <- Record.load_resume_record(state.store, state.agent_id, reference),
         %{"state" => "ready", "fence" => current_fence} when current_fence > fence <-
           record["execution"] do
      adopt_ready(state, record)
    else
      {:error, _} = error -> error
      _ -> {:error, :checkpoint_pending}
    end
  end

  defp resumable_record(_state, _reference, _opts), do: {:error, :checkpoint_pending}

  defp confirmed_admission?(
         %{continuation_reference: %{run_id: run, revision: expected}},
         %{"revision" => revision, "execution" => %{"run_id" => run}} = record,
         expected,
         %{"operation" => "claim"}
       )
       when is_integer(expected) do
    # A later revision fences the old CAS. At the initial revision the two
    # claim commands compete for that same CAS, and only a confirmed claim
    # can authorize any execution.
    revision > expected or
      (revision == expected and Record.initial_request_receipt(record) != nil)
  end

  defp confirmed_admission?(
         state,
         %{"execution" => %{"run_id" => run}, "receipts" => receipts},
         expected,
         %{"operation" => operation, "operation_id" => operation_id} = command
       )
       when operation in ["create", "start"] do
    with %{"run_id" => ^run, "operation" => ^operation, "digest" => digest} <-
           receipts[operation_id] do
      Transition.digest({state.store.namespace, :agent, state.agent_id}, expected, command) ==
        {:ok, digest}
    else
      _ -> false
    end
  end

  defp confirmed_admission?(_, _, _, _), do: false

  defp adopt_ready(state, record) do
    case state_from_record(state, record) do
      %{status: :paused} = restored ->
        {:ok, record,
         %{restored | continuation_checkpoint: nil, continuation_checkpoint_error: nil}}

      _ ->
        {:error, :checkpoint_pending}
    end
  end

  defp prepare_owned_resume(state, record, reference, opts) do
    %{continuation_config: config, catalog: catalog} = state

    with :ok <- Record.resume_ready(record),
         {:ok, historical} <- historical_definition(config, catalog, record) do
      execution = record["execution"]

      base =
        case execution["progress"]["conversation_usage"] do
          nil -> Usage.sum([])
          data -> Usage.from_map!(data)
        end

      opts = Keyword.put(opts, :request_id, execution["request_id"])
      run = {:resume, reference, base, execution["pause_trace"], historical}
      {:ok, state, opts, run}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def checkpoint(state) do
    case state.continuation_checkpoint do
      nil ->
        {:reply, :ok, state}

      token ->
        case ExAgent.Continuation.retry_checkpoint(state.store, token) do
          {:ok, %{record: record, receipt: receipt}} ->
            state =
              Cancellation.publish_cancellation(
                state,
                record,
                Cancellation.cancellation_receipt(token, receipt)
              )

            state =
              state_from_record(
                %{
                  state
                  | continuation_checkpoint: nil,
                    continuation_checkpoint_error: nil,
                    continuation_abort: nil
                },
                record
              )

            {:reply, :ok, state |> Cancellation.watch() |> Queue.drain()}

          {:error, reason} ->
            error = Persistence.checkpoint_error(token, reason)
            {:reply, {:error, error}, %{state | continuation_checkpoint_error: error}}
        end
    end
  end

  def reset(%{continuation_config: config} = state) do
    case fenced_record(state) do
      {:error, :superseded} ->
        Lifecycle.stop_superseded(state)

      {:error, :not_found} ->
        {:reply, :ok, Persistence.clear_history(state)}

      {:seed, _} ->
        Persistence.reset_snapshot(state)

      {:ok, %{"execution" => %{"state" => terminal}} = record, state}
      when terminal in ~w(completed failed denied expired cancelled) ->
        candidate = %{
          Persistence.clear_history(state)
          | revision: record["snapshot"]["revision"] + 1
        }

        command = %{
          "record_id" => record["record_id"],
          "operation" => "reset_snapshot",
          "operation_id" => generate_id("reset_"),
          "actor_id" => "exagent-server",
          "payload" => %{
            "snapshot" =>
              ExAgent.Continuation.Record.snapshot_data(Persistence.snapshot(candidate))
          }
        }

        token =
          Checkpoint.token(config.store.namespace, state.agent_id, record["revision"], command)

        limit = Map.get(config, :max_checkpoint_bytes, ExAgent.Continuation.Record.max_bytes())

        case ExAgent.Retention.check(token, limit, :checkpoint) do
          :ok ->
            case ExAgent.Continuation.retry_checkpoint(state.store, token) do
              {:ok, %{record: saved}} ->
                {:reply, :ok,
                 Queue.drain(
                   state_from_record(
                     %{
                       state
                       | history_index: HistoryPage.new([]),
                         activity_run_id: nil,
                         activities: []
                     },
                     saved
                   )
                 )}

              {:error, reason} ->
                error = Persistence.checkpoint_error(token, reason)

                {:reply, {:error, error},
                 %{
                   state
                   | continuation_checkpoint: token,
                     continuation_checkpoint_error: error,
                     status: :blocked
                 }}
            end

          {:error, _} = error ->
            {:reply, error, state}
        end

      {:ok, record, state} ->
        {:reply, {:error, :continuation_pending}, state_from_record(state, record)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  # The record may only differ from the fence because this Server's own attempt
  # advanced it and then ended without reporting (a crashed worker or a failed
  # abort). That attempt's claim is unique, so adopt the stored state.
  def fenced_record(state, reference \\ nil) do
    loaded =
      if reference,
        do: Record.load_resume_record(state.store, state.agent_id, reference),
        else: Store.load_record(state.store, :agent, state.agent_id)

    case loaded do
      {:ok, record} ->
        cond do
          reference && state.current ->
            {:error, :busy}

          ExAgent.Continuation.Writer.snapshot_fence(record) == state.snapshot_fence ->
            {:ok, record, state}

          own_attempt?(state.continuation_reference, record) ->
            {:ok, record, state_from_record(state, record)}

          true ->
            {:error, :superseded}
        end

      {:error, :not_found} when state.snapshot_fence != :absent ->
        {:error, :superseded}

      {:error, :legacy_snapshot} when is_nil(reference) ->
        Fork.confirm_seed(state.store, state.agent_id, state.snapshot_fence)

      error ->
        error
    end
  end

  defp own_attempt?(%{record_id: id, run_id: run, attempt_id: attempt}, record)
       when is_binary(attempt),
       do:
         record["record_id"] == id and record["execution"]["run_id"] == run and
           record["execution"]["attempt_id"] == attempt

  defp own_attempt?(_, _), do: false

  def waiting?(state),
    do:
      state.continuation_config != nil and state.current == nil and
        state.continuation_checkpoint == nil and
        state.status in [:paused, :blocked, :reset_required]

  def load(store, id, nil, _, _), do: Persistence.load_snapshot(store, id)

  def load(store, id, config, agent, catalog) do
    case Store.load_record(store, :agent, id) do
      {:error, :not_found} ->
        Persistence.load_snapshot(nil, id)

      {:error, :legacy_snapshot} ->
        with {:ok, snapshot} <- Fork.load_seed(store, id),
             {:ok, restored} <- Persistence.restore_snapshot(snapshot),
             do: {:ok, Map.put(restored, :snapshot_fence, Fork.seed_fence(snapshot))}

      {:ok, record} ->
        restore_record(record, config, agent, catalog)

      error ->
        error
    end
  end

  defp restore_record(record, config, agent, catalog) do
    with {:ok, {snapshot, messages}} <-
           Record.snapshot_with_history(
             record["snapshot"],
             {config.store.namespace, :agent, config.id}
           ),
         {:ok, model, adoption_required?} <-
           agent |> restore_run_model(config, catalog, record) |> Catalog.classify(catalog) do
      messages =
        if ExAgent.Continuation.GuardrailEvidence.unreviewed_reconciled_response?(record),
          do: Enum.drop(messages, -1),
          else: messages

      status =
        case record["execution"]["state"] do
          state when state in ~w(pending ready) ->
            :paused

          state when state in ~w(claimed uncertain) ->
            :blocked

          _ ->
            cond do
              ExAgent.Continuation.Frame.open_batch?(messages) -> :reset_required
              adoption_required? -> :blocked
              true -> :idle
            end
        end

      {:ok,
       %{
         history: messages,
         output_guarded: snapshot.output_guarded,
         accepted_rows: snapshot.accepted_rows,
         metadata: snapshot.metadata,
         usage: Snapshot.usage_struct(snapshot),
         model: model,
         revision: snapshot.revision,
         snapshot_fence: ExAgent.Continuation.Writer.snapshot_fence(record),
         status: status,
         continuation: Record.runtime_reference(record, config.id),
         continuation_request_id: record["execution"]["request_id"]
       }}
    end
  end

  defp restore_run_model(agent, config, catalog, record) do
    case historical_definition(config, catalog, record) do
      {:ok, {%ExAgent{} = historical, binding}} ->
        with {:ok, _} <- ExAgent.Continuation.Frame.model_from_record(historical, record, binding),
             do: {:ok, agent.model, not RunHeader.open?(RunHeader.status(record))}

      {:ok, nil} ->
        with {:ok, model} <- ExAgent.Continuation.Frame.model_from_record(agent, record, config),
             do: {:ok, model, false}

      {:ok, {:adopted, current?}} ->
        {:ok, agent.model, not current?}

      {:error, _} = error ->
        error
    end
  end

  defp historical_definition(_config, nil, record) do
    if Record.adopted_binding(record),
      do: {:error, {:adopted_definition_requires, :catalog}},
      else: {:ok, nil}
  end

  defp historical_definition(config, catalog, %{"record_version" => 1} = record) do
    identity = Catalog.record_identity(record)

    case Record.adopted_binding(record) do
      nil ->
        with {:ok, entry} <- Catalog.resolve(catalog, identity) do
          if Catalog.matches?(config, identity) do
            {:ok, nil}
          else
            with {:ok, binding} <-
                   ExAgent.Continuation.Writer.config(Catalog.binding(entry, config)),
                 :ok <- definition(entry.agent, binding) do
              {:ok, {entry.agent, binding}}
            end
          end
        end

      adopted ->
        identity =
          Map.put(Catalog.identity(adopted), :handoff_policies, adopted["handoff_policies"])

        with {:ok, _} <- Catalog.resolve(catalog, identity),
             do: {:ok, {:adopted, Catalog.matches?(config, identity)}}
    end
  end

  defp historical_definition(_config, _catalog, _record),
    do: {:error, :invalid_continuation_frame}

  def state_from_record(state, record) do
    case restore_record(
           record,
           state.continuation_config,
           state.agent,
           state.catalog
         ) do
      {:ok, restored} ->
        previous_count = tuple_size(state.history_index.messages)
        state = HistoryPage.update(state, restored.history)

        state =
          HistoryPage.publish(
            state,
            Persistence.restored_rows(restored, state.max_history_bytes),
            previous_count
          )

        %{
          state
          | output_guarded?:
              state.definition_output_guarded? or HistoryPage.restored_guarded?(restored),
            usage: restored.usage,
            model: restored.model,
            snapshot_metadata: Fork.lineage(state.snapshot_metadata, restored.metadata),
            revision: restored.revision,
            snapshot_fence: restored.snapshot_fence,
            continuation_reference: restored.continuation,
            continuation_request_id: restored.continuation_request_id,
            status: if(state.current, do: :running, else: restored.status)
        }

      _ ->
        %{state | status: :blocked}
    end
  end

  def definition(_agent, nil), do: :ok

  def definition(agent, config) do
    rules = ExAgent.Run.Capabilities.guardrails!(agent.capabilities)

    with :ok <- ExAgent.Tool.CodeMode.check_durable(agent, :agent),
         :ok <- ExAgent.Continuation.GuardrailEvidence.support(agent, rules, config),
         {:ok, _} <- ExAgent.Continuation.HandoffCatalog.bind(agent, config),
         do: :ok
  end
end
