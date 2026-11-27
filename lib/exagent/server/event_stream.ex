defmodule ExAgent.Server.EventStream do
  @moduledoc false

  require Logger

  alias ExAgent.{Chat, Event, PubSub, Retention, RunEvent}
  alias ExAgent.Chat.Activity
  alias ExAgent.Event.Buffer
  alias ExAgent.Server.{Draft, Lifecycle}

  def attach(%{event_buffer: nil} = state, _pid, :demand),
    do: {:reply, {:error, :event_buffer_disabled}, state}

  def attach(state, pid, delivery) do
    cond do
      Map.has_key?(state.attachments, pid) ->
        {:reply, :ok, attach_reader(state, pid, delivery)}

      map_size(state.attachments) >= 1024 ->
        {:reply, {:error, :too_many_attachments}, state}

      true ->
        attachments = Map.put(state.attachments, pid, Process.monitor(pid))
        state = Lifecycle.activity(%{state | attachments: attachments})
        {:reply, :ok, attach_reader(state, pid, delivery)}
    end
  end

  def detach(state, pid) do
    case Map.pop(state.attachments, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, attachments} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, drop_attachment(state, pid, attachments)}
    end
  end

  def events_since(state, pid, cursor, limit, max_bytes, notice) do
    if is_nil(notice) or match?({^notice, _}, state.event_readers[pid]) do
      {:reply, Buffer.page(state, cursor, limit || state.event_count, max_bytes), state}
    else
      {:reply, {:error, :stale_notice}, state}
    end
  end

  def publish_run_event(state, current, event) do
    case server_event_element(event) do
      nil ->
        state

      {type, data} ->
        data =
          if type == :run_started, do: Map.put(data, :prompt, event.data[:prompt]), else: data

        lineage = Map.take(event, [:run_id, :root_run_id, :parent_run_id])
        broadcast(state, type, current, event_payload(event, type, data), lineage)
    end
  end

  # The Server settles the root separately, after confirming persistence.
  # Child outcomes become status-only events for observers of the run tree.
  defp server_event_element(%RunEvent{parent_run_id: parent, type: type, data: data})
       when is_binary(parent) and type in [:run_finished, :run_failed, :run_paused] do
    status =
      case type do
        :run_finished -> :succeeded
        :run_paused -> :paused
        :run_failed -> if(data[:reason] == :cancelled, do: :cancelled, else: :failed)
      end

    {:child_run_stopped, %{status: status}}
  end

  defp server_event_element(%RunEvent{type: :job_started, data: data}), do: {:job_started, data}
  defp server_event_element(event), do: RunEvent.element(event)

  defp event_payload(
         %RunEvent{type: :output_partial, data: %{payload: payload}},
         :output_partial,
         _
       ),
       do: payload

  defp event_payload(_, type, data), do: Event.payload(type, data)

  # Without a RunEvent's lineage, the run is its own root.
  def broadcast(state, type, cur, payload, lineage \\ nil) do
    seq = state.seq + 1
    run_id = cur[:run_id]
    lineage = lineage || %{run_id: run_id, root_run_id: run_id, parent_run_id: nil}

    event =
      Event.new(
        type: type,
        seq: seq,
        emitter_id: state.emitter_id,
        source:
          if(
            type in [
              :server_request_queued,
              :server_stopped,
              :server_request_cancelled,
              :approval_decided,
              :deferred_result_supplied
            ],
            do: :server,
            else: :run
          ),
        agent_id: state.agent_id,
        run_id: lineage.run_id,
        root_run_id: lineage.root_run_id,
        parent_run_id: lineage.parent_run_id,
        namespace: state.namespace,
        request_id: cur.request_id,
        payload: draft_policy(state, type, payload),
        metadata: if(type == :server_stopped, do: %{}, else: state.metadata)
      )

    case PubSub.broadcast(state.pubsub, state.topic, event) do
      :ok -> :ok
      {:error, _} -> Logger.warning("exagent pubsub broadcast failed")
    end

    %{state | seq: seq}
    |> remember_draft(event)
    |> remember_activity(event)
    |> Buffer.push(event)
    |> notify_readers()
  end

  defp draft_policy(state, type, payload) when type in [:text_delta, :commentary_delta],
    do: Map.put(payload, :output_guarded?, state.output_guarded?)

  defp draft_policy(_state, _type, payload), do: payload

  defp remember_draft(
         %{event_buffer: buffer, current: %{run_id: id} = current} = state,
         %Event{
           type: type,
           run_id: id,
           root_run_id: id,
           parent_run_id: nil,
           payload: %{text: text} = payload
         }
       )
       when type in [:text_delta, :commentary_delta] and not is_nil(buffer) and is_binary(text) do
    if Draft.visible?(state.output_guarded?, payload) do
      field = if type == :text_delta, do: :draft, else: :commentary
      current = Map.update!(current, field, &Draft.append(&1, text))
      checked? = current.stream_checked? or payload[:stream_checked?] === true
      %{state | current: %{current | stream_checked?: checked?}}
    else
      state
    end
  end

  defp remember_draft(state, _event), do: state

  defp remember_activity(%{event_buffer: nil} = state, _event), do: state

  defp remember_activity(
         state,
         %Event{type: :run_started, run_id: id, root_run_id: id, parent_run_id: nil} = event
       ) do
    observe_activity(%{state | activity_run_id: id, activities: []}, event)
  end

  defp remember_activity(
         %{activity_run_id: id} = state,
         %Event{root_run_id: id, run_id: id, type: type} = event
       )
       when type in [:run_finished, :run_paused, :run_failed, :server_request_cancelled] do
    if type != :server_request_cancelled or
         Chat.cancellation_confirmation(event.payload) in [:cancelled, :uncertain] do
      {activities, _} = Activity.close_children(state.activities)
      %{state | activities: activities}
    else
      state
    end
  end

  defp remember_activity(%{activity_run_id: id} = state, %Event{root_run_id: id} = event)
       when is_binary(id) and event.type in [:run_started, :child_run_stopped, :job_started],
       do: observe_activity(state, event)

  defp remember_activity(state, _event), do: state

  defp observe_activity(state, event) do
    activity = event |> Activity.from_event() |> Retention.detach_slices()
    {activities, _} = Activity.observe(state.activities, activity)
    %{state | activities: activities}
  end

  defp attach_reader(state, pid, :demand) do
    if Map.has_key?(state.event_readers, pid) do
      state
    else
      state = %{state | event_readers: Map.put(state.event_readers, pid, {nil, nil})}
      arm_reader(state, pid, state.seq > 0)
    end
  end

  defp attach_reader(state, _pid, :none), do: state

  def drop_attachment(state, pid, attachments) do
    Lifecycle.activity(%{
      state
      | attachments: attachments,
        event_waiters: MapSet.delete(state.event_waiters, pid),
        event_readers: Map.delete(state.event_readers, pid)
    })
  end

  # Track one outstanding notice and the last accepted {notice, seq} per
  # demand reader. No event pages are retained for acknowledgement.
  def acknowledge_events(state, pid, notice, {:ok, emitter, seq}) do
    case state.event_readers[pid] do
      {_, {^notice, ^seq}} when emitter == state.emitter_id ->
        {:reply, :ok, state}

      {^notice, previous}
      when emitter == state.emitter_id and seq <= state.seq and
             (is_nil(previous) or seq >= elem(previous, 1)) ->
        readers = Map.put(state.event_readers, pid, {nil, {notice, seq}})
        {:reply, :ok, arm_reader(%{state | event_readers: readers}, pid, seq < state.seq)}

      {^notice, _} ->
        {:reply, {:error, {:cursor_expired, Buffer.head(state)}}, state}

      _ ->
        {:reply, {:error, :stale_notice}, state}
    end
  end

  defp arm_reader(state, pid, true),
    do: %{state | event_readers: notify_reader(pid, state.event_readers)}

  defp arm_reader(state, pid, false),
    do: %{state | event_waiters: MapSet.put(state.event_waiters, pid)}

  defp notify_readers(state) do
    readers = Enum.reduce(state.event_waiters, state.event_readers, &notify_reader/2)
    %{state | event_waiters: MapSet.new(), event_readers: readers}
  end

  defp notify_reader(pid, readers) do
    ref = make_ref()
    send(pid, {:exagent_events_ready, self(), ref})
    Map.update!(readers, pid, fn {nil, previous} -> {ref, previous} end)
  end

  def broadcast_cancellation(state, request, status, persistence, payload) do
    broadcast(
      state,
      :server_request_cancelled,
      request,
      cancellation_payload(payload, status, persistence)
    )
  end

  def cancellation_payload(payload, status, persistence) do
    Map.merge(payload, %{status: status, persistence: persistence})
  end

  def cancellation_error(reason) do
    case Event.error_payload(reason) do
      %{partial: partial} = payload -> %{payload | partial: Map.delete(partial, :status)}
      payload -> payload
    end
  end
end
