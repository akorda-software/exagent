defmodule ExAgent.Server.Turn do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{
    Catalog,
    CheckpointError,
    Event,
    RunError,
    RuntimeCheckpoint,
    UsageCoverage
  }

  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Message.Usage
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  alias ExAgent.Server.{
    AcceptedRows,
    Cancellation,
    Draft,
    EventStream,
    HistoryPage,
    Lifecycle,
    Persistence,
    Queue,
    Request
  }

  @forwarded_request_options Request.forwarded_options()
  @empty_usage Usage.sum([])

  def start(state, prompt, opts, reply_to, run \\ :new) do
    state = Lifecycle.activity(state)
    prompt = Request.detach_prompt(prompt)
    id = Request.request_id(opts)

    {reference, run_id, base_usage, pause_trace, historical} =
      case run do
        :new ->
          {nil, generate_id("run_"), state.usage, nil, nil}

        {:admitted, run_id} ->
          {nil, run_id, state.usage, nil, nil}

        {:resume, ref, base, pause_trace, historical} ->
          {ref, ref.run_id, base, pause_trace, historical}
      end

    parent = self()
    owner_token = make_ref()
    # A claim can commit before the Server receives its revision from the writer.
    attempt_id = if state.continuation_config, do: ExAgent.Run.new_id("attempt")

    {agent, continuation} =
      historical || {%{state.agent | model: state.model}, state.continuation_config}

    label = Request.turn_label(if(reply_to == :event, do: :send_message, else: :chat))
    admission = Request.admission(state, prompt, opts)

    output =
      if admission == :ok,
        do: Request.turn_output(state, agent, opts, label),
        else: {:ok, agent}

    {agent, admission, output_rejected?} =
      case output do
        {:ok, effective} -> {effective, admission, false}
        {:error, _} = error -> {agent, error, true}
      end

    config = Observability.configuration(state.observability, opts)

    operation =
      if config do
        Observability.start(
          config,
          :run,
          Map.merge(
            Observability.ids(%{
              run_id: run_id,
              root_run_id: run_id,
              agent_id: state.agent_id,
              request_id: id
            }),
            Observability.agent_attributes(agent.name)
          ),
          opts[:trace_context],
          pause_trace
        )
      end

    run_opts =
      build_run_opts(state, run_id, opts)
      |> Keyword.put(:observability, config)
      |> Keyword.put(:observability_operation, operation)
      |> Keyword.put(:trace_context, Observability.context(operation))

    run_opts =
      if continuation do
        config =
          continuation
          |> Map.put(:snapshot_fence, state.snapshot_fence)
          |> Map.put(:on_snapshot_fence, fn fence, projection ->
            send(parent, {:snapshot_fence, owner_token, fence, projection})
          end)
          |> Map.put(:on_stale_lease, fn -> send(parent, {:stale_lease, owner_token}) end)
          |> Map.put(:snapshot_base_usage, base_usage)
          |> Map.put(:snapshot_metadata, ExAgent.SnapshotData.snapshot_metadata(state))
          |> Map.put(:snapshot_output_guarded, state.output_guarded?)
          |> Map.put(:snapshot_history_limit, state.max_history_bytes)
          |> Map.put(:request_id, id)
          |> Map.put(:attempt_id, attempt_id)
          |> Map.put(:on_writer, fn writer ->
            GenServer.call(parent, {:continuation_writer, run_id, owner_token, writer}, :infinity)
          end)

        Keyword.put(run_opts, :continuation, config)
      else
        Keyword.put(run_opts, :on_steering, fn handle ->
          GenServer.call(parent, {:open_steering, handle}, :infinity)
        end)
      end

    catalog = state.catalog

    partial = %{
      output: nil,
      messages: if(output_rejected?, do: state.history, else: run_opts[:message_history]),
      new_messages: [],
      usage: @empty_usage,
      model: agent.model,
      run_step: 0,
      run_id: run_id,
      root_run_id: run_id,
      status: :running,
      usage_status: :unknown
    }

    task =
      ExAgent.RuntimeTask.start(fn ->
        case admission do
          {:error, reason} ->
            {:error,
             %RunError{
               reason: ExAgent.Retention.reason(reason),
               partial: ExAgent.Result.from_terminal(%{partial | status: :failed})
             }}

          :ok ->
            cond do
              reference ->
                agent
                |> ExAgent.resume_internal(reference, run_opts)
                |> Catalog.classify(catalog)

              is_struct(prompt, JobNotice) ->
                ExAgent.run_internal(
                  agent,
                  JobNotice.text(prompt),
                  Keyword.put(run_opts, :job_notice, prompt)
                )

              true ->
                ExAgent.run_internal(agent, prompt, run_opts)
            end
        end
      end)

    %{
      state
      | status: :running,
        last_failure: nil,
        current: %{
          ref: task.ref,
          kind:
            cond do
              reference -> :resume
              reply_to == :event -> :message
              true -> :chat
            end,
          started_at: System.system_time(:millisecond),
          pid: task.pid,
          writer: nil,
          resume_reference: reference,
          historical_definition?: not is_nil(historical),
          attempt_id: attempt_id,
          owner_token: owner_token,
          reply_to: reply_to,
          request_id: id,
          run_id: run_id,
          admission_key: Request.turn_key(opts[:idempotency_key]),
          output_override_rejected?: output_rejected?,
          progress: partial,
          draft: %Draft{},
          commentary: %Draft{},
          stream_checked?: false,
          base_usage: base_usage,
          observation: operation,
          observability: config
        }
    }
  end

  defp build_run_opts(state, run_id, opts) do
    parent = self()
    history = Keyword.get(opts, :message_history) || state.history

    opts
    |> Keyword.take(@forwarded_request_options)
    |> Keyword.merge(
      message_history: history,
      prepend_instructions: history == [],
      run_id: run_id,
      runtime_namespace: state.namespace,
      max_history_bytes: min(state.max_history_bytes, state.agent.max_history_bytes),
      on_event: fn event -> GenServer.call(parent, {:run_event_ack, event}, :infinity) end,
      on_progress: fn progress ->
        GenServer.call(parent, {:run_progress_ack, run_id, progress}, :infinity)
      end
    )
  end

  def steering_handle(%{continuation_config: config} = state, _id, _bytes)
      when not is_nil(config),
      do: {:reply, ExAgent.Continuation.Capabilities.reject(:steering), state}

  def steering_handle(%{current: %{run_id: id, steering: handle}} = state, id, bytes) do
    reply =
      cond do
        Lifecycle.conversation_draining?(state) -> {:error, :unavailable}
        bytes <= state.max_input_bytes -> {:ok, handle}
        true -> {:error, {:input_too_large, %{bytes: bytes, limit: state.max_input_bytes}}}
      end

    {:reply, reply, state}
  end

  def steering_handle(state, _id, _bytes),
    do: {:reply, {:error, :run_not_active}, state}

  def abort_active(state) do
    cur = state.current
    _ = Task.Supervisor.terminate_child(ExAgent.TaskSupervisor, cur.pid)
    {:error, error} = result = failure(cur, :cancelled, :cancelled)

    state =
      finish(state, result, {:cancelled, EventStream.cancellation_error(error)}, :last_progress)

    cond do
      state.status == :superseded ->
        {:stop, {:shutdown, :superseded}, {:error, state.checkpoint_error}, state}

      Lifecycle.superseded?(state) ->
        {:stop, {:shutdown, :superseded}, :ok, state}

      true ->
        {:reply, :ok, state}
    end
  end

  def failure(cur, reason, status, accounting \\ nil) do
    # The last progress message may predate admission of in-flight work. Keep
    # its observed subtotals if there is no accounting from the Store.
    accounting = accounting || UsageCoverage.incomplete(cur.progress.usage)

    partial =
      cur.progress
      |> Map.merge(accounting)
      |> Map.put(:status, status)

    {:error,
     %RunError{
       reason: ExAgent.Retention.reason(reason),
       partial: ExAgent.Result.from_terminal(partial)
     }}
  end

  def finish_run(state, {:error, %RunError{reason: :follow_up_not_pending}} = result, source),
    do: finish(state, result, :no_event, source)

  def finish_run(%{current: %{writer: writer}} = state, {:error, _} = result, source)
      when is_pid(writer) do
    case Cancellation.external_cancellation(state) do
      {:ok, cancellation} ->
        {_result, state} = Cancellation.stop_cancelled_worker(state, {:ok, cancellation})
        state

      _ ->
        finish(state, result, nil, source)
    end
  end

  def finish_run(state, result, source), do: finish(state, result, nil, source)

  def finish(state, outcome, terminal, observation_source, reconcile \\ &Function.identity/1) do
    Observability.within(state.current.observation, fn ->
      finish_observed(state, outcome, terminal, observation_source, reconcile)
    end)
  end

  defp finish_observed(state, outcome, terminal, observation_source, reconcile) do
    cur = state.current
    Process.demonitor(cur.ref, [:flush])

    {outcome, observation_source} =
      case outcome do
        {:ok, result} when is_map(result) -> {{:ok, result}, observation_source}
        {:error, _} = error -> {error, observation_source}
        _ -> {failure(cur, :missing_terminal_result, :failed), :last_progress}
      end

    {outcome, state, status} = apply_run_outcome(state, outcome, observation_source)
    state = Lifecycle.activity(reconcile.(%{state | current: nil, status: status}))

    Observability.run_result(cur.observation, outcome, observation_source)
    Observability.finish(cur.observation, outcome)

    state = finish_event(state, cur, terminal, outcome)

    if match?({:call, _}, cur.reply_to) do
      {:call, from} = cur.reply_to

      reply =
        if status == :superseded and match?({:error, %RunError{}}, outcome),
          do: {:error, :superseded},
          else: outcome

      GenServer.reply(from, reply)
    end

    if Lifecycle.superseded?(state),
      do: Lifecycle.cancel_superseded(state),
      else: Queue.drain(state)
  end

  defp finish_event(state, _cur, :no_event, _outcome), do: state

  defp finish_event(state, cur, {:cancelled, payload}, _outcome),
    do:
      EventStream.broadcast_cancellation(
        state,
        cur,
        :cancelled,
        Persistence.status(state),
        payload
      )

  defp finish_event(state, cur, nil, outcome) do
    {type, payload} =
      case outcome do
        {:ok, %{status: :paused} = result} -> {:run_paused, Event.result_payload(result)}
        {:ok, result} -> {:run_finished, Event.result_payload(result)}
        {:error, reason} -> {:run_failed, Event.error_payload(reason)}
      end

    state =
      if type == :run_failed,
        do: %{state | last_failure: ExAgent.Chat.failure(cur.run_id, payload)},
        else: state

    EventStream.broadcast(
      state,
      type,
      cur,
      Map.put(payload, :persistence, Persistence.status(state))
    )
  end

  # Writer.open registers synchronously before its first Store transition.
  # Until then the attempt's partial result is provisional. A failed resume
  # still requires recovery before queued turns can start.
  defp apply_run_outcome(
         %{continuation_config: config} = state,
         {:error, %RunError{reason: :superseded}} = outcome,
         _
       )
       when not is_nil(config),
       do: {outcome, state, :superseded}

  defp apply_run_outcome(state, {:error, %RunError{reason: :follow_up_not_pending}} = outcome, _),
    do: {outcome, state, :idle}

  # This turn failed before taking ownership of the supplied history or doing IO.
  defp apply_run_outcome(
         %{continuation_config: nil, current: %{output_override_rejected?: true}} = state,
         {:error, %RunError{}} = outcome,
         _
       ),
       do: {outcome, state, :idle}

  defp apply_run_outcome(
         %{
           continuation_config: config,
           continuation_checkpoint: nil,
           current: %{writer: nil, resume_reference: reference}
         } = state,
         {:error, %RunError{}} = outcome,
         :confirmed
       )
       when not is_nil(config), do: {outcome, state, if(reference, do: :blocked, else: :idle)}

  defp apply_run_outcome(state, outcome, _source) do
    cur = state.current
    previous_count = tuple_size(state.history_index.messages)

    progress =
      case outcome do
        {:ok, result} -> result
        {:error, %RunError{partial: partial}} -> partial
        _ -> cur.progress
      end

    projection = cur[:projection]
    {state, retention_error} = integrate(state, confirmed_history(progress, projection), outcome)

    outcome =
      if retention_error,
        do:
          {:error,
           %RunError{
             reason: retention_error,
             partial: ExAgent.Result.from_terminal(%{progress | status: :failed})
           }},
        else: outcome

    {outcome, state} =
      if state.continuation_config do
        token = Map.get(progress, :continuation_checkpoint) || state.continuation_checkpoint
        state = publish_confirmed_rows(state, projection, previous_count)

        {outcome,
         %{
           state
           | continuation_reference: Map.get(progress, :continuation),
             continuation_request_id: cur.request_id,
             continuation_checkpoint: token,
             continuation_checkpoint_error:
               token && Persistence.run_checkpoint_error(token, outcome)
         }}
      else
        rows = HistoryPage.candidate(state, outcome)

        {reply, state} =
          RuntimeCheckpoint.commit(state, :agent, outcome, &Persistence.snapshot(&1, rows),
            observability: cur.observability,
            trace_context: Observability.context(cur.observation)
          )

        state =
          if is_nil(state.checkpoint_error),
            do: HistoryPage.publish(state, rows, previous_count),
            else: state

        {reply, state}
      end

    status =
      cond do
        match?({:error, %CheckpointError{reason: :superseded}}, outcome) -> :superseded
        state.continuation_checkpoint -> :blocked
        progress[:status] == :paused -> :paused
        match?({:failed_turn, _, _}, projection) -> historical_status(cur)
        state.continuation_config && match?({:error, _}, outcome) -> :blocked
        true -> historical_status(cur)
      end

    {outcome, state, status}
  end

  defp historical_status(%{historical_definition?: true}), do: :blocked
  defp historical_status(_), do: :idle

  defp confirmed_history(progress, {:failed_turn, history, _rows}) do
    {:ok, messages} = ExAgent.Message.from_json(history)
    Map.put(progress, :messages, messages)
  end

  defp confirmed_history(progress, _projection), do: progress

  defp publish_confirmed_rows(state, nil, _), do: state

  defp publish_confirmed_rows(state, {:failed_turn, history, rows}, previous_count),
    do: publish_confirmed_rows(state, {history, rows}, previous_count)

  defp publish_confirmed_rows(state, {history, rows}, previous_count) do
    rows =
      rows
      |> AcceptedRows.matching(history, state.history)
      |> AcceptedRows.trim(state.max_history_bytes)

    HistoryPage.publish(state, rows, previous_count)
  end

  defp integrate(state, progress, outcome) do
    {usage, retention_error} =
      merge_usage(
        if(state.continuation_config, do: state.current.base_usage, else: state.usage),
        Map.get(progress, :usage)
      )
      |> ExAgent.Retention.usage()

    state = HistoryPage.update(state, reusable_history(state, progress, outcome))

    state = %{
      state
      | model:
          if(state.current.historical_definition?,
            do: state.model,
            else: Map.get(progress, :model, state.model)
          ),
        usage: usage
    }

    {state, retention_error}
  end

  # A sibling failure, cancellation or worker loss can mask a guardrail
  # decision. Only a completed live turn can promote its candidate history.
  defp reusable_history(%{continuation_config: nil} = state, progress, {:error, %RunError{} = e}) do
    if state.guarded_history? or guardrail_failure?(e.reason),
      do: state.history,
      else: Map.get(progress, :messages, state.history)
  end

  defp reusable_history(state, progress, _), do: Map.get(progress, :messages, state.history)

  defp guardrail_failure?({:guardrail_tripped, _, _, _}), do: true
  defp guardrail_failure?({:capability_failed, ExAgent.Guardrail, _, _}), do: true
  defp guardrail_failure?({:tool_execution_failed, _, reason}), do: guardrail_failure?(reason)
  defp guardrail_failure?(%RunError{reason: reason}), do: guardrail_failure?(reason)
  defp guardrail_failure?(_), do: false

  defp merge_usage(acc, nil), do: acc

  defp merge_usage(acc, usage) do
    Usage.add(
      %{acc | details: ExAgent.SnapshotData.json(acc.details)},
      %{usage | details: ExAgent.SnapshotData.json(usage.details)}
    )
  end
end
