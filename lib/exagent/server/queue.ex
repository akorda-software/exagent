defmodule ExAgent.Server.Queue do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{Event, Retention, Server}
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Store.FollowUps

  alias ExAgent.Server.{
    Admission,
    ContinuationOps,
    EventStream,
    Lifecycle,
    Persistence,
    Request,
    Turn
  }

  def turns(state) do
    queued =
      for {{_, opts}, _, run_id} <- :queue.to_list(state.pending) do
        status =
          if MapSet.member?(state.pending_cancellations, run_id),
            do: :cancellation_unconfirmed,
            else: :queued

        turn(run_id, opts[:request_id], opts[:idempotency_key], status)
      end

    {:reply, {:ok, live_turn(state) ++ queued}, state}
  end

  def receipt(state, key) do
    case Admission.lookup(state, key) do
      {{:ok, {:existing, row}}, state} ->
        {:reply, {:ok, Admission.receipt(state, row)}, state}

      {{:error, :not_found}, %{continuation_config: nil} = state} ->
        {:reply, {:error, :receipt_not_durable}, state}

      {error, state} ->
        {:reply, error, state}
    end
  end

  # Check for a retry before busy, checkpoint and queue gates. A positive
  # result never authorizes dispatch. Fresh claims below recheck atomically.
  def keyed(state, kind, prompt, opts, from) do
    with :ok <- Request.output_override_available(state, opts),
         :ok <- Request.valid_request_id(opts[:request_id]),
         :ok <- Request.size_limit({prompt, opts}, state.max_input_bytes, :input_too_large) do
      digest = Admission.fingerprint(kind, prompt, opts)

      case Admission.lookup(state, opts[:idempotency_key]) do
        {{:ok, {:existing, %{"fingerprint" => ^digest} = row}}, state} ->
          {:reply, {:ok, Admission.receipt(state, row)}, state}

        {{:ok, {:existing, _}}, state} ->
          {:reply, {:error, :idempotency_conflict}, state}

        {{:error, :not_found}, state} ->
          opts =
            opts
            |> Keyword.put(:request_id, Request.request_id(opts))
            |> Keyword.put(:admission_intent, {digest, generate_id("run_")})

          Server.handle_call({kind, prompt, opts}, from, state)

        {{:error, :unavailable}, state} ->
          {:reply, {:error, {:delivery_unconfirmed, Request.request_id(opts)}}, state}

        {error, state} ->
          {:reply, error, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def follow_up_notice(state, store, notice, opts) do
    with %{store: scoped} <-
           state.continuation_config || {:error, :follow_up_requires_conversation},
         true <-
           (store.namespace == state.namespace and Retention.Subject.same_store?(scoped, store)) or
             {:error, :wrong_follow_up_store},
         true <- state.status == :idle or {:error, :busy},
         true <- JobNotice.valid?(notice) or {:error, :invalid_prompt},
         :ok <- Request.approve_admission(state, opts),
         :ok <- Request.admission(state, notice, opts),
         {:ok, row} <- FollowUps.access(store, {:find, notice.job_id}),
         true <-
           (row.conversation == state.agent_id and row.topic == notice.follow_up) or
             {:error, :wrong_follow_up_store} do
      run = {:admitted, FollowUps.run_id(notice.job_id)}
      {:reply, :ok, Turn.start(state, notice, opts, :event, run)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def admit(state, {_, _, opts} = request, from) do
    case Request.output_override_available(state, opts) do
      :ok -> admit_request(state, request, from)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp admit_request(%{status: :running} = state, {kind, _, _}, _from)
       when kind in [:chat, :send_if_idle],
       do: {:reply, {:error, :busy}, state}

  defp admit_request(%{status: status} = state, {kind, _, _} = request, from)
       when (kind in [:chat, :send_if_idle] and status in [:paused, :blocked, :reset_required]) or
              (kind in [:send_message, :steer] and status == :blocked) do
    case ContinuationOps.fenced_record(state) do
      {:error, :superseded} -> Lifecycle.stop_superseded(state)
      {:ok, _, %{status: status} = adopted} -> continuation_wait(request, from, status, adopted)
      _ -> {:reply, {:error, :continuation_pending}, state}
    end
  end

  defp admit_request(state, {:chat, prompt, opts}, from) do
    case Request.request_admission(state, {prompt, opts}, opts[:request_id], :chat) do
      :ok ->
        {:noreply, Turn.start(state, prompt, opts, {:call, from})}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp admit_request(%{status: :idle} = state, {kind, prompt, opts}, _from)
       when kind in [:send_message, :send_if_idle, :steer] do
    case Request.request_admission(state, {prompt, opts}, opts[:request_id], kind) do
      :ok ->
        reserve_turn(state, opts, fn state, receipt ->
          state = Turn.start(state, prompt, opts, :event, {:admitted, receipt.run_id})
          {:reply, {:ok, receipt}, state}
        end)

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp admit_request(state, {kind, prompt, opts}, from) when kind in [:send_message, :steer] do
    id = Request.request_id(opts)
    queued_opts = Keyword.put(opts, :request_id, id)
    entry = {prompt, queued_opts}
    bytes = :erlang.external_size(entry)

    with :ok <- Request.request_admission(state, entry, opts[:request_id], kind) do
      cond do
        :queue.len(state.pending) >= state.max_pending or
            state.pending_bytes + bytes > state.max_pending_bytes ->
          {:reply, {:error, :queue_full}, state}

        # Without an idle timer to recheck the fence, a waiting Server reads it
        # before admitting a turn that could otherwise never start.
        state.idle_timeout == :infinity and ContinuationOps.waiting?(state) ->
          case ContinuationOps.fenced_record(state) do
            {:error, :superseded} ->
              Lifecycle.stop_superseded(state)

            {:ok, _, %{status: status} = adopted} when status != state.status ->
              Server.handle_call({kind, prompt, opts}, from, adopted)

            {:ok, _, adopted} ->
              queue_request(adopted, kind, prompt, queued_opts, bytes)

            _ ->
              queue_request(state, kind, prompt, queued_opts, bytes)
          end

        true ->
          queue_request(state, kind, prompt, queued_opts, bytes)
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp queue_request(state, kind, prompt, queued_opts, bytes) do
    reserve_turn(state, queued_opts, fn state, receipt ->
      enqueue(state, kind, prompt, queued_opts, bytes, receipt)
    end)
  end

  defp reserve_turn(state, opts, dispatch) do
    if opts[:admission_intent] do
      case Admission.claim(state, opts) do
        {{:ok, {:new, row}}, state} -> dispatch.(state, Admission.receipt(state, row))
        {{:ok, {:existing, row}}, state} -> {:reply, {:ok, Admission.receipt(state, row)}, state}
        {error, state} -> {:reply, error, state}
      end
    else
      dispatch.(state, Admission.admitted(generate_id("run_"), Request.request_id(opts)))
    end
  end

  defp live_turn(%{current: %{run_id: id, request_id: request_id} = current}),
    do: [turn(id, request_id, current[:admission_key], :running)]

  defp live_turn(%{status: status, continuation_reference: %{run_id: id}} = state)
       when status in [:paused, :blocked],
       do: [turn(id, state.continuation_request_id, nil, status)]

  defp live_turn(_), do: []

  defp turn(run_id, request_id, key, status) do
    %{
      run_id: run_id,
      request_id: Retention.detach_binary(request_id),
      admission_key: Request.turn_key(key),
      status: status
    }
  end

  defp enqueue(state, kind, prompt, queued_opts, bytes, receipt) do
    entry = {{Request.detach_prompt(prompt), queued_opts}, bytes, receipt.run_id}

    {pending, position} =
      if kind == :steer,
        do: {:queue.in_r(entry, state.pending), :front},
        else: {:queue.in(entry, state.pending), :back}

    state =
      Lifecycle.activity(%{state | pending: pending, pending_bytes: state.pending_bytes + bytes})

    state = EventStream.broadcast(state, :server_request_queued, receipt, %{position: position})
    {:reply, {:ok, receipt}, state}
  end

  defp continuation_wait(request, from, status, state)
       when status not in [:paused, :blocked, :reset_required],
       do: Server.handle_call(request, from, state)

  defp continuation_wait(_request, _from, _status, state),
    do: {:reply, {:error, :continuation_pending}, state}

  def cancel_queued(state, run_id) do
    case Enum.split_while(:queue.to_list(state.pending), fn {_, _, id} -> id != run_id end) do
      {before, [entry | rest]} ->
        case resolve_queued_cancellation(state, entry, :cancelled) do
          {:ok, payload, state} ->
            state = %{state | pending: :queue.from_list(before ++ rest)}
            {:ok, finish_queued_cancellation(state, entry, payload)}

          {:error, reason, state} ->
            pending = MapSet.put(state.pending_cancellations, run_id)
            {:error, reason, %{state | pending_cancellations: pending}}
        end

      {_, []} ->
        :not_found
    end
  end

  def cancel_all(state, reason) do
    {state, result} =
      Enum.reduce(:queue.to_list(state.pending), {state, :ok}, fn {_, _, run_id} = entry,
                                                                  {state, result} ->
        reason =
          if MapSet.member?(state.pending_cancellations, run_id), do: :cancelled, else: reason

        case resolve_queued_cancellation(state, entry, reason) do
          {:ok, payload, state} ->
            {finish_queued_cancellation(state, entry, payload), result}

          {:error, error, state} ->
            persistence =
              Persistence.unconfirmed_cancellation(Persistence.status(state).mode, error)

            payload = queued_cancellation(reason, persistence)
            {finish_queued_cancellation(state, entry, payload), {:error, :result_unconfirmed}}
        end
      end)

    {%{state | pending: :queue.new()}, result}
  end

  defp resolve_queued_cancellation(state, {{_, opts}, _, _}, reason) do
    volatile = %{mode: :disabled, status: :confirmed, revision: 0, error: nil}

    case opts[:idempotency_key] && Admission.cancel(state, opts, reason) do
      {{:ok, {:existing, row}}, state} ->
        receipt = Admission.receipt(state, row)
        {:ok, queued_cancellation(receipt.reason, receipt.persistence), state}

      {{:error, :idempotency_expired}, state} ->
        {:ok, queued_cancellation(reason, volatile), state}

      {{:error, reason}, state} ->
        {:error, reason, state}

      nil ->
        {:ok, queued_cancellation(reason, volatile), state}
    end
  end

  defp queued_cancellation(reason, persistence),
    do:
      EventStream.cancellation_payload(
        Event.error_payload(reason),
        :cancelled_before_start,
        persistence
      )

  defp finish_queued_cancellation(state, {{_, opts}, bytes, run_id}, payload) do
    state = %{
      state
      | pending_bytes: state.pending_bytes - bytes,
        pending_cancellations: MapSet.delete(state.pending_cancellations, run_id)
    }

    request = %{run_id: run_id, request_id: opts[:request_id]}
    EventStream.broadcast(state, :server_request_cancelled, request, payload)
  end

  def drain(state) do
    if Lifecycle.conversation_draining?(state),
      do: Lifecycle.await_turn_boundary(state),
      else: dispatch_pending(state)
  end

  defp dispatch_pending(%{checkpoint_error: error} = state) when not is_nil(error), do: state

  defp dispatch_pending(%{status: status} = state)
       when status in [:paused, :blocked, :reset_required],
       do: state

  defp dispatch_pending(%{current: current} = state) when not is_nil(current), do: state

  defp dispatch_pending(state), do: drain_queue(state, state.pending, :queue.new())

  defp drain_queue(state, pending, deferred) do
    case :queue.out(pending) do
      {:empty, _} ->
        %{state | status: :idle, pending: deferred}

      {{:value, {{prompt, opts}, bytes, run_id} = entry}, rest} ->
        if MapSet.member?(state.pending_cancellations, run_id) do
          case resolve_queued_cancellation(state, entry, :cancelled) do
            {:ok, payload, state} ->
              state |> finish_queued_cancellation(entry, payload) |> drain_queue(rest, deferred)

            {:error, _reason, state} ->
              drain_queue(state, rest, :queue.in(entry, deferred))
          end
        else
          if Lifecycle.conversation_draining?(state) do
            Lifecycle.await_turn_boundary(%{state | pending: :queue.join(deferred, pending)})
          else
            Turn.start(
              %{
                state
                | pending: :queue.join(deferred, rest),
                  pending_bytes: state.pending_bytes - bytes
              },
              prompt,
              opts,
              :event,
              {:admitted, run_id}
            )
          end
        end
    end
  end
end
