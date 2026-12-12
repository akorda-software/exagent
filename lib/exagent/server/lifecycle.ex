defmodule ExAgent.Server.Lifecycle do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{Catalog, Event, PubSub, Retention, ServerCall, Store}
  alias ExAgent.Event.Buffer
  alias ExAgent.Message.Usage
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  alias ExAgent.Server.{
    AcceptedRows,
    Admission,
    Cancellation,
    ContinuationOps,
    EventStream,
    Fork,
    HistoryPage,
    Persistence,
    Queue,
    Request,
    State,
    Turn
  }

  @payload_limits [:max_input_bytes, :max_pending_bytes, :max_history_bytes]

  # Values are validated in the caller, so configuration errors raise before a
  # process exists; init only performs Store IO and restore validation.
  def prepare!(opts) do
    agent = opts[:agent]
    unless match?(%ExAgent{}, agent), do: invalid!(:agent, "must be an %ExAgent{} struct")
    namespace = opts[:namespace]
    id = generated_id(opts[:agent_id], "agent_")

    case ExAgent.RuntimeIdentity.validate(namespace, id) do
      :ok -> :ok
      {:error, :invalid_namespace} -> invalid!(:namespace, "must be nil or a UTF-8 string")
      {:error, _} -> invalid!(:agent_id, "must be a UTF-8 string without the reserved prefix")
    end

    store = scoped_store!(opts[:store], namespace)
    idle_timeout = ExAgent.CallTimeout.validate!(Keyword.get(opts, :idle_timeout, :infinity))

    if idle_timeout != :infinity and is_nil(store),
      do: invalid!(:idle_timeout, "requires a Store")

    missing = Keyword.get(opts, :missing, :create)
    unless missing in [:create, :error], do: invalid!(:missing, "must be :create or :error")
    metadata = Keyword.get(opts, :metadata, %{})
    unless is_map(metadata), do: invalid!(:metadata, "must be a map")

    snapshot_metadata =
      case ExAgent.SnapshotData.prepare_metadata(store, metadata) do
        {:ok, prepared} -> prepared
        {:error, _} -> invalid!(:metadata, "must encode as a JSON object with a Store")
      end

    max_pending = Keyword.get(opts, :max_pending, 8)

    unless is_integer(max_pending) and max_pending >= 0,
      do: invalid!(:max_pending, "must be a non-negative integer")

    limits =
      Map.new(@payload_limits, fn key ->
        value = Keyword.get(opts, key, Map.fetch!(%State{}, key))

        unless is_integer(value) and value in 1..67_108_864,
          do: invalid!(key, "must be an integer in 1..67108864")

        {key, value}
      end)

    observability = Keyword.get(opts, :observability, agent.observability)
    event_buffer = Buffer.options!(Keyword.get(opts, :event_buffer, []), "Server")
    catalog = opts[:catalog]
    continuation = continuation!(opts[:continuation], store, id)

    unless observability in [nil, false] or is_struct(observability, Observability),
      do: invalid!(:observability, "must be nil, false or an observability configuration")

    unless is_nil(catalog) or (is_struct(catalog, Catalog) and not is_nil(continuation)),
      do: invalid!(:catalog, "requires a catalogue and :continuation")

    %{
      agent: agent,
      agent_id: id,
      namespace: namespace,
      store: store,
      idle_timeout: idle_timeout,
      missing: missing,
      pubsub: pubsub!(opts[:pubsub]),
      metadata: metadata,
      snapshot_metadata: snapshot_metadata,
      max_pending: max_pending,
      max_admission_receipts:
        Admission.limit!(Keyword.get(opts, :max_admission_receipts, Admission.default_limit())),
      limits: limits,
      observability: observability,
      event_buffer: event_buffer,
      continuation: continuation,
      catalog: catalog
    }
  end

  defp generated_id(value, prefix) when value in [nil, false], do: generate_id(prefix)
  defp generated_id(value, _), do: value

  defp scoped_store!(store, namespace) do
    Store.scoped(store, namespace)
  rescue
    FunctionClauseError -> invalid!(:store, "must be nil, :ets, a module or {module, config}")
  end

  defp pubsub!(pubsub) do
    PubSub.normalize(pubsub)
  rescue
    FunctionClauseError ->
      invalid!(:pubsub, "must be nil, :none, :local, a module or {module, config}")
  end

  defp continuation!(nil, _, _), do: nil

  defp continuation!(config, store, id) when is_map(config) and not is_struct(config) do
    reserved = [:store, :id | ExAgent.Continuation.Writer.runtime_keys()]

    if Enum.any?(reserved, &Map.has_key?(config, &1)),
      do: invalid!(:continuation, "must not set :store, :id or Server-owned run keys")

    case ExAgent.Continuation.Writer.config(config |> Map.put(:store, store) |> Map.put(:id, id)) do
      {:ok, config} -> config
      {:error, reason} -> invalid!(:continuation, continuation_expectation(config, reason))
    end
  end

  defp continuation!(_, _, _), do: invalid!(:continuation, "must be nil or a map")

  defp continuation_expectation(%{model_codec: codec}, :invalid_continuation_configuration)
       when is_non_struct_map(codec) and not is_map_key(codec, :dump),
       do: ":model_codec is missing :dump"

  defp continuation_expectation(%{model_codec: codec}, :invalid_continuation_configuration)
       when is_non_struct_map(codec) and not is_map_key(codec, :load),
       do: ":model_codec is missing :load"

  defp continuation_expectation(_, reason), do: "is invalid (#{inspect(reason)})"

  defp invalid!(key, expectation),
    do: raise(ArgumentError, "invalid Server option #{inspect(key)}: #{expectation}")

  def init(prepared) do
    %{store: store, agent_id: id, agent: agent, limits: limits} = prepared
    # Retention can enumerate this owner before its first durable read. An
    # initializer registered after the fence refuses to load the subject.
    :ok = ExAgent.Runtime.Index.track_owner(:agent, prepared.namespace, id)

    with :ok <- Retention.Subject.open?(store, id),
         {:ok, restored} <-
           ContinuationOps.load(
             store,
             id,
             prepared.continuation,
             agent,
             prepared.catalog
           ),
         false <- prepared.missing == :error and Map.get(restored, :absent, false),
         :ok <- Request.size_limit(restored.history, limits.max_history_bytes, :history_too_large),
         :ok <- ExAgent.Retention.check(restored.usage, ExAgent.Retention.usage_bytes(), :usage) do
      :ok = ExAgent.Runtime.Index.register(:server, prepared.namespace, id)

      guards = ExAgent.Run.Capabilities.guardrails!(agent.capabilities)

      definition_output_guarded? =
        AcceptedRows.guarded_definition?(agent) or
          Enum.any?(guards, &(&1.stage in [:stream, :output])) or
          (not is_nil(prepared.continuation) and
             ExAgent.Continuation.GuardrailEvidence.guarded?(guards))

      history = Retention.detach_slices(restored.history)

      {:ok,
       %State{
         agent: agent,
         model: Map.get(restored, :model, agent.model),
         agent_id: id,
         namespace: prepared.namespace,
         history: history,
         history_index:
           HistoryPage.new(history, Persistence.restored_rows(restored, limits.max_history_bytes)),
         guarded_history?: guards != [] or agent.handoffs != [],
         definition_output_guarded?: definition_output_guarded?,
         output_guarded?: definition_output_guarded? or HistoryPage.restored_guarded?(restored),
         usage: restored.usage,
         revision: restored.revision,
         snapshot_fence: Map.get(restored, :snapshot_fence, :absent),
         status: Map.get(restored, :status, :idle),
         continuation_config: prepared.continuation,
         catalog: prepared.catalog,
         conversation_gate: prepared.conversation_gate,
         continuation_reference: Map.get(restored, :continuation),
         continuation_request_id: Map.get(restored, :continuation_request_id),
         topic: Event.agent_topic(id, prepared.namespace),
         pubsub: prepared.pubsub,
         store: store,
         idle_timeout: prepared.idle_timeout,
         observability: prepared.observability,
         max_pending: prepared.max_pending,
         max_admission_receipts: prepared.max_admission_receipts,
         max_input_bytes: limits.max_input_bytes,
         max_pending_bytes: limits.max_pending_bytes,
         max_history_bytes: limits.max_history_bytes,
         metadata: prepared.metadata,
         snapshot_metadata: Fork.lineage(prepared.snapshot_metadata, restored[:metadata]),
         event_buffer: prepared.event_buffer,
         emitter_id: generate_id("emitter_")
       }
       |> activity()}
    else
      true -> {:stop, :not_found}
      {:error, reason} -> {:stop, {:restore_failed, reason}}
    end
  end

  def conversation_drain(state, from) do
    if conversation_draining?(state) do
      start_drain(state, from)
    else
      {:reply, {:error, :unsupported_request}, state}
    end
  end

  def retention_drain(state, kind, store, id, fence, from) do
    if kind == :agent and state.namespace == store.namespace and state.agent_id == id and
         Retention.Subject.same_store?(state.store, store) do
      if Retention.Subject.current_fence?(store, kind, id, fence),
        do: start_drain(state, from),
        else: {:reply, {:error, :missing_fence}, state}
    else
      {:reply, :different_owner, state}
    end
  end

  def set_model(%{status: status} = state, _model)
      when status in [:paused, :blocked, :reset_required],
      do: {:reply, {:error, :continuation_pending}, state}

  def set_model(%{status: :running} = state, _model),
    do: {:reply, {:error, :busy}, state}

  def set_model(state, spec) do
    case resolve_model(spec) do
      {:ok, model} -> {:reply, :ok, %{state | model: model, agent: %{state.agent | model: model}}}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp resolve_model(%_{} = model), do: {:ok, model}
  defp resolve_model(spec), do: ExAgent.Model.resolve(spec)

  def runtime_info(state, limit, cursor) do
    reply =
      with {:ok, events} <- Buffer.page(state, cursor, limit) do
        current =
          if cur = state.current do
            %{
              request_id: cur.request_id,
              run_id: cur.run_id,
              kind: cur.kind,
              started_at: cur.started_at,
              step: Map.get(cur.progress, :run_step)
            }
          end

        role =
          case List.last(state.history) do
            %ExAgent.Message.Request{} -> :request
            %ExAgent.Message.Response{} -> :response
            _ -> nil
          end

        {:ok,
         %{
           version: 1,
           kind: :server,
           status: state.status,
           agent_id: state.agent_id,
           namespace: state.namespace,
           emitter_id: state.emitter_id,
           persistence: ExAgent.Runtime.hide_causes(Persistence.status(state)),
           continuation: state.continuation_reference,
           current: current,
           usage: Usage.for_export(state.usage),
           pending: %{count: :queue.len(state.pending), bytes: state.pending_bytes},
           history: %{
             count: length(state.history),
             bytes: Retention.bytes(state.history),
             last_role: role
           },
           events: events,
           process: ExAgent.Runtime.process_stats(),
           idle_ms: idle_ms(state),
           attachments: map_size(state.attachments)
         }}
      end

    {:reply, reply, state}
  end

  def health(state) do
    {:reply,
     {:ok,
      %{
        status: state.status,
        pending: :queue.len(state.pending),
        pending_bytes: state.pending_bytes,
        persistence: Persistence.status(state),
        agent_id: state.agent_id,
        emitter_id: state.emitter_id,
        namespace: state.namespace,
        continuation: state.continuation_reference
      }}, state}
  end

  # A cluster registry kept another owner after a partition healed. A run in
  # progress finishes, since its effects may have happened; queued turns are
  # cancelled, never started, and the Server stops so callers reach the owner
  # that was kept. The Store keeps arbitrating what each of them confirmed.
  def superseded(%{current: nil} = state, _kept),
    do: {:stop, {:shutdown, :superseded}, cancel_superseded(state)}

  def superseded(state, kept),
    do: {:noreply, %{state | superseded_by: kept}}

  def drained(%{conversation_drain: waiters} = state) do
    {state, cancellations} = Queue.cancel_all(state, :stopped)
    result = with :ok <- cancellations, do: drain_persistence(state)
    state = stopped(state, :stopped)
    Enum.each(waiters, &GenServer.reply(&1, result))
    {:stop, {:shutdown, :drained}, state}
  end

  def idle(state) do
    state = %{state | idle_timer: nil}
    remaining = state.idle_timeout - idle_ms(state)

    cond do
      conversation_draining?(state) ->
        {:noreply, state}

      # Queued turns wait for a decision; recheck that this Server still owns them.
      ContinuationOps.waiting?(state) and not :queue.is_empty(state.pending) ->
        case ContinuationOps.fenced_record(state) do
          {:error, :superseded} ->
            {:stop, {:shutdown, :superseded}, cancel_superseded(state)}

          {:ok, _, adopted} ->
            {:noreply, rearm_idle(Queue.drain(adopted))}

          _ ->
            {:noreply, rearm_idle(state)}
        end

      state.status not in [:idle, :paused] or state.current != nil or
        not :queue.is_empty(state.pending) or map_size(state.attachments) > 0 or
        state.checkpoint_error != nil or state.continuation_checkpoint != nil ->
        {:noreply, state}

      remaining > 0 ->
        {:noreply, schedule_idle(state, remaining)}

      # A request already in the mailbox is activity: read it before deciding.
      match?({:message_queue_len, n} when n > 0, Process.info(self(), :message_queue_len)) ->
        {:noreply, schedule_idle(state, 0)}

      true ->
        {:stop, {:shutdown, :idle}, stopped(state, :idle)}
    end
  end

  def conversation_draining?(state),
    do:
      state.conversation_drain != [] or
        ExAgent.Conversations.Activation.draining?(state.conversation_gate)

  defp idle_ms(state), do: System.monotonic_time(:millisecond) - state.last_activity

  def activity(state) do
    state = Cancellation.watch(%{state | last_activity: System.monotonic_time(:millisecond)})

    if state.idle_timer == nil and state.idle_timeout != :infinity,
      do: schedule_idle(state, state.idle_timeout),
      else: state
  end

  defp schedule_idle(state, delay),
    do: %{state | idle_timer: :erlang.start_timer(delay, self(), :idle)}

  defp rearm_idle(%{idle_timer: nil} = state), do: schedule_idle(state, state.idle_timeout)
  defp rearm_idle(state), do: state

  defp stopped(state, reason),
    do:
      EventStream.broadcast(%{state | stopped?: true}, :server_stopped, %{request_id: nil}, %{
        reason: reason
      })

  defp start_drain(state, from) do
    {:noreply,
     await_turn_boundary(%{state | conversation_drain: [from | state.conversation_drain]})}
  end

  def await_turn_boundary(%{current: nil, conversation_drain: waiters} = state)
      when waiters != [] do
    send(self(), :conversation_drained)
    state
  end

  def await_turn_boundary(state), do: state

  defp drain_persistence(%{checkpoint_error: error, continuation_checkpoint: token})
       when not is_nil(error) or not is_nil(token),
       do: {:error, :result_unconfirmed}

  defp drain_persistence(%{continuation_config: config, status: :blocked} = state)
       when not is_nil(config) do
    case Store.load_record(state.store, :agent, state.agent_id) do
      {:ok, %{"execution" => %{"state" => "claimed"}}} -> {:error, :result_unconfirmed}
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _} -> {:error, :result_unconfirmed}
    end
  end

  defp drain_persistence(_), do: :ok

  def finish_info(state) do
    if superseded?(state),
      do: {:stop, {:shutdown, :superseded}, state},
      else: {:noreply, state}
  end

  def superseded?(state), do: state.status == :superseded or is_pid(state.superseded_by)

  def cancel_superseded(state) do
    {state, _} = Queue.cancel_all(state, :superseded)
    stopped(state, :superseded)
  end

  def stop_superseded(state),
    do: {:stop, {:shutdown, :superseded}, {:error, :superseded}, cancel_superseded(state)}

  def terminate({ServerCall, :stop, reason, ref}, state) when is_reference(ref) do
    result = stop_and_reject_unread(state)
    send(ref, {ServerCall, :stopped, ref, result})
    exit_stopped(reason)
  end

  def terminate(_reason, state) do
    stop_and_reject_unread(state)
    :ok
  end

  # Preserve the public exit reason after consuming the system stop token.
  # An exit exception for a normal shutdown is logged as a callback failure.
  defp exit_stopped(reason)
       when reason in [:normal, :shutdown] or
              (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown) do
    Process.flag(:trap_exit, false)
    Process.exit(self(), reason)
  end

  defp exit_stopped(reason), do: exit(reason)

  defp stop_and_reject_unread(state) do
    result = if state.stopped?, do: :ok, else: stop_work(state)
    # A marker bounds the drain even when new callers keep arriving. Later
    # calls only observe death and therefore remain unconfirmed.
    marker = make_ref()
    send(self(), marker)
    reject_unread(marker)
    result
  end

  defp stop_work(state) do
    {state, active_result} = stop_active(state, state.current)
    {state, queue_result} = Queue.cancel_all(state, :stopped)
    stopped(state, :stopped)

    with :ok <- active_result, do: queue_result
  end

  defp stop_active(state, nil), do: {state, :ok}

  defp stop_active(state, cur) do
    with {:call, from} <- cur.reply_to,
         do: GenServer.reply(from, {:error, :result_unconfirmed})

    result =
      case Cancellation.stop_worker(cur) do
        :ok -> :ok
        {:error, _} -> {:error, :result_unconfirmed}
      end

    {:error, error} = Turn.failure(cur, :stopped, :cancelled)
    persistence = Persistence.unconfirmed_cancellation(Persistence.status(state).mode, nil)

    {EventStream.broadcast_cancellation(
       state,
       cur,
       :cancelled,
       persistence,
       EventStream.cancellation_error(error)
     ), result}
  end

  defp reject_unread(marker) do
    receive do
      ^marker ->
        :ok

      {:"$gen_call", {pid, _} = from, _request} when is_pid(pid) ->
        GenServer.reply(from, {:exagent_unread, self()})
        reject_unread(marker)

      _ ->
        reject_unread(marker)
    end
  end

  def format_status(%{state: state} = status) do
    ExAgent.Runtime.format_status(status, %{
      status: state.status,
      history: {:redacted, length(state.history)},
      pending: :queue.len(state.pending),
      metadata: {:redacted, map_size(state.metadata)}
    })
  end
end
