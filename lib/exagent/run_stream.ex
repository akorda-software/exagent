defmodule ExAgent.RunStream do
  @moduledoc false

  # Only the next demand releases the worker past its last public event. This
  # bounds the bridge, not an adapter's independent HTTP push buffers. Progress
  # also waits for a correlated guardian ACK so accumulated snapshots cannot queue.
  def new(agent, prompt, opts),
    do: stream(fn run_opts -> ExAgent.run_internal(agent, prompt, run_opts) end, opts)

  def resume(agent, reference, opts),
    do: stream(fn run_opts -> ExAgent.resume_internal(agent, reference, run_opts) end, opts)

  defp stream(execute, opts) do
    Stream.resource(
      fn -> open(execute, opts) end,
      &next/1,
      &close/1
    )
  end

  defp open(execute, opts) do
    opts = ExAgent.Observability.OpenTelemetry.options(opts)
    owner = self()
    ref = make_ref()

    {guardian, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        owner_monitor = Process.monitor(owner)
        guardian = self()

        {worker, worker_monitor} =
          :erlang.spawn_opt(fn -> run(owner, guardian, ref, execute, opts) end, [
            :link,
            :monitor
          ])

        send(owner, {ref, :ready, worker})
        guard(owner, owner_monitor, worker, worker_monitor, ref, nil)
      end)

    receive do
      {^ref, :ready, worker} ->
        %{
          owner: owner,
          guardian: guardian,
          monitor: monitor,
          worker: worker,
          ref: ref,
          done: false
        }

      {:DOWN, ^monitor, :process, ^guardian, reason} ->
        exit(ExAgent.Retention.reason({:stream_start_failed, reason}))
    end
  end

  defp run(owner, guardian, ref, execute, opts) do
    await_demand(ref)
    event_sink = Keyword.get(opts, :on_event)
    progress_sink = Keyword.get(opts, :on_progress)

    on_event = fn event ->
      safe_call(event_sink, event)

      if event.type == :text_delta do
        send(owner, {ref, :event, {:delta, event.data.text}})
        await_demand(ref)
      end
    end

    on_progress = fn partial ->
      unless Process.get(ref) == :cancelled do
        progress_ref = make_ref()
        send(guardian, {ref, :progress, progress_ref, partial})

        receive do
          {^ref, :progress_ack, ^progress_ref} -> :ok
          {^ref, :cancel} -> cancel_run(ref)
        end

        safe_call(progress_sink, partial)
      end
    end

    opts =
      opts
      |> Keyword.put(:stream_text, true)
      |> Keyword.put(:on_event, on_event)
      |> Keyword.put(:on_progress, on_progress)

    terminal =
      case execute.(opts) do
        {:ok, result} -> {:result, result}
        {:error, error} -> {:error, error}
      end

    # Send via the guardian: its monitor cannot overtake this terminal and
    # manufacture a second outcome if the worker exits immediately afterwards.
    send(guardian, {ref, :terminal, terminal})
  catch
    :throw, :exagent_stream_cancelled -> :ok
  end

  defp await_demand(ref) do
    receive do
      {^ref, :demand} -> :ok
      {^ref, :cancel} -> cancel_run(ref)
    end
  end

  defp cancel_run(ref) do
    Process.put(ref, :cancelled)
    throw(:exagent_stream_cancelled)
  end

  defp next(%{owner: owner}) when owner != self(), do: wrong_owner!()
  defp next(%{done: true} = state), do: {:halt, state}

  defp next(state) do
    %{ref: ref, worker: worker, monitor: monitor, guardian: guardian} = state
    send(worker, {ref, :demand})

    receive do
      {^ref, :event, {:delta, _} = event} ->
        {[event], state}

      {^ref, :event, terminal} ->
        close(state)
        {[terminal], %{state | done: true}}

      {:DOWN, ^monitor, :process, ^guardian, reason} ->
        exit(ExAgent.Retention.reason({:stream_owner_failed, reason}))
    end
  end

  defp close(%{owner: owner}) when owner != self(), do: wrong_owner!()
  defp close(%{done: true}), do: :ok

  defp close(state) do
    monitor = state.monitor

    if Process.alive?(state.guardian) do
      send(state.guardian, {state.ref, :close})

      receive do
        {:DOWN, ^monitor, :process, _, _} -> :ok
      after
        1_000 -> Process.exit(state.guardian, :kill)
      end
    end

    # A healthy guardian has already stopped the worker. If it died during
    # close, a worker trapping exits can still be waiting for demand.
    Process.exit(state.worker, :kill)
    Process.demonitor(monitor, [:flush])
    flush(state.ref)
  end

  defp wrong_owner!,
    do: raise(ArgumentError, "a suspended run stream can only be resumed or halted by its owner")

  defp guard(owner, owner_monitor, worker, worker_monitor, ref, partial) do
    receive do
      {^ref, :progress, progress_ref, result} ->
        send(worker, {ref, :progress_ack, progress_ref})
        guard(owner, owner_monitor, worker, worker_monitor, ref, result)

      {:EXIT, ^worker, _} ->
        guard(owner, owner_monitor, worker, worker_monitor, ref, partial)

      {^ref, :terminal, terminal} ->
        send(owner, {ref, :event, terminal})
        finished(owner_monitor, worker, worker_monitor, ref)

      {^ref, :close} ->
        cancel(worker, worker_monitor, ref)

      {:DOWN, ^owner_monitor, :process, ^owner, _} ->
        cancel(worker, worker_monitor, ref)

      {:DOWN, ^worker_monitor, :process, ^worker, reason} ->
        if partial do
          partial = %{
            partial
            | output: nil,
              status: :failed,
              usage_status: :partial,
              usage: ExAgent.Message.Usage.partial(partial.usage),
              cost_cents: nil,
              cost_status: :unknown
          }

          error = %ExAgent.RunError{
            reason: ExAgent.Retention.reason({:worker_exit, reason}),
            partial: partial
          }

          send(owner, {ref, :event, {:error, error}})
          # This monitor notification was consumed here; cancellation must not
          # wait for the same DOWN a second time.
          finished(owner_monitor, nil, nil, ref)
        else
          exit(ExAgent.Retention.reason({:stream_worker_failed, reason}))
        end
    end
  end

  defp finished(owner_monitor, worker, worker_monitor, ref) do
    receive do
      {^ref, :close} -> cancel(worker, worker_monitor, ref)
      {:DOWN, ^owner_monitor, :process, _, _} -> cancel(worker, worker_monitor, ref)
      {:DOWN, ^worker_monitor, :process, ^worker, _} -> finished(owner_monitor, nil, nil, ref)
      {^ref, :progress, _, _} -> finished(owner_monitor, worker, worker_monitor, ref)
      {:EXIT, ^worker, _} -> finished(owner_monitor, worker, worker_monitor, ref)
    end
  end

  defp cancel(nil, _, _), do: :ok

  defp cancel(worker, monitor, ref) do
    send(worker, {ref, :cancel})

    receive do
      {:DOWN, ^monitor, :process, ^worker, _} -> :ok
    after
      100 ->
        Process.exit(worker, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^worker, _} -> :ok
        end
    end
  end

  defp flush(ref) do
    receive do
      {^ref, :event, _} -> flush(ref)
      {^ref, :ready, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp safe_call(fun, value) when is_function(fun, 1) do
    fun.(value)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_call(_, _), do: :ok
end
