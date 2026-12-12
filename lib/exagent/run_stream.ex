defmodule ExAgent.RunStream do
  @moduledoc false

  alias ExAgent.Run.{Capabilities, Config, Lifecycle, Result, StreamPartial}
  alias ExAgent.UsageCoverage

  # Lazy bridge behind ExAgent.run_stream/3. The guardian is a broker with one
  # delivery per demand: any process of the run (the worker, tool tasks) hands
  # it a public element and blocks until the consumer's next demand after that
  # element was delivered. The worker itself starts gated, so an element the
  # consumer has not asked for is never produced, and at most one element waits
  # in the owner's mailbox. This bounds the bridge, not an adapter's independent
  # HTTP push buffers. Progress also waits for a correlated guardian ACK so
  # accumulated snapshots cannot queue.
  def new(agent, prompt, opts),
    do:
      stream(
        fn run_opts, admitted ->
          opts = Config.internal_run_options!(run_opts)
          Lifecycle.run(Config.definition!(agent), prompt, opts, &defer/2, admitted)
        end,
        agent.capabilities,
        opts
      )

  def resume(agent, reference, opts),
    do:
      stream(
        fn run_opts, admitted ->
          opts = Config.internal_run_options!(run_opts, "run", [:continuation])
          Lifecycle.resume(agent, reference, opts, &defer/2, admitted)
        end,
        resume_capabilities(agent),
        opts
      )

  defp resume_capabilities(%ExAgent{} = agent), do: agent.capabilities
  defp resume_capabilities(%ExAgent.Catalog{}), do: []

  def bind_capabilities(capabilities) do
    case Process.get({__MODULE__, :guardian}) do
      {guardian, ref} -> send(guardian, {ref, :capabilities, capabilities})
      nil -> :ok
    end
  end

  # Only the consuming process observes a stream terminal, after worker
  # teardown, including a terminal the guardian synthesized after a crash.
  defp defer(capabilities, result), do: {:closed_attempt, capabilities, result}

  defp stream(execute, capabilities, opts) do
    Stream.resource(
      fn -> open(execute, opts, capabilities) end,
      &next/1,
      &close/1
    )
  end

  defp open(execute, opts, capabilities) do
    opts = ExAgent.Observability.OpenTelemetry.options(opts)
    owner = self()
    ref = make_ref()

    {guardian, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        owner_monitor = Process.monitor(owner)
        guardian = self()
        start = make_ref()

        {worker, worker_monitor} =
          :erlang.spawn_opt(fn -> run(guardian, ref, start, execute, opts) end, [
            :link,
            :monitor
          ])

        send(owner, {ref, :ready, worker})

        guard(%{
          owner: owner,
          owner_monitor: owner_monitor,
          worker: worker,
          worker_monitor: worker_monitor,
          capabilities: capabilities,
          ref: ref,
          partial: nil,
          queue: :queue.new(),
          # the emitter of the last delivered element, released by the next demand
          delivered: {worker, start},
          demand: false,
          terminal: nil
        })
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

  defp run(guardian, ref, start, execute, opts) do
    await_release(guardian, ref, start)
    Process.put({__MODULE__, :active}, ref)
    Process.put({__MODULE__, :guardian}, {guardian, ref})
    event_sink = Keyword.get(opts, :on_event)
    progress_sink = Keyword.get(opts, :on_progress)

    # Called from the run process and from its tool tasks.
    on_event = fn event ->
      safe_call(event_sink, event)

      case ExAgent.RunEvent.element(event) do
        nil -> :ok
        element -> deliver(guardian, ref, element)
      end
    end

    checkpoint = fn partial ->
      unless cancelled?(ref) do
        progress_ref = make_ref()
        monitor = Process.monitor(guardian)
        send(guardian, {ref, :progress, self(), progress_ref, partial})

        receive do
          {^ref, :progress_ack, ^progress_ref} -> Process.demonitor(monitor, [:flush])
          {^ref, :cancel} -> cancel_run(ref, monitor)
          {:DOWN, ^monitor, :process, _, _} -> cancel_run(ref, nil)
        end
      end
    end

    {on_progress, on_stream_progress} =
      if progress_sink do
        on_progress = fn partial ->
          checkpoint.(partial)
          unless cancelled?(ref), do: safe_call(progress_sink, partial)
        end

        {on_progress, nil}
      else
        {checkpoint, fn base, update -> checkpoint.({base, update}) end}
      end

    opts =
      opts
      |> Keyword.put(:stream_text, true)
      |> Keyword.put(:on_event, on_event)
      |> Keyword.put(:on_progress, on_progress)
      |> Keyword.put(:on_stream_progress, on_stream_progress)

    terminal = execute.(opts, checkpoint)

    # Send via the guardian: its monitor cannot overtake this terminal and
    # manufacture a second outcome if the worker exits immediately afterwards.
    send(guardian, {ref, :terminal, terminal})
  catch
    :throw, :exagent_stream_cancelled -> :ok
  end

  defp deliver(guardian, ref, element) do
    unless cancelled?(ref) do
      tag = make_ref()
      monitor = Process.monitor(guardian)
      send(guardian, {ref, :emit, self(), tag, element})

      receive do
        {^tag, :resume} -> Process.demonitor(monitor, [:flush])
        {^tag, :cancel} -> cancel_run(ref, monitor)
        {^ref, :cancel} -> cancel_run(ref, monitor)
        {:DOWN, ^monitor, :process, _, _} -> cancel_run(ref, nil)
      end
    end

    :ok
  end

  defp await_release(guardian, ref, tag) do
    monitor = Process.monitor(guardian)

    receive do
      {^tag, :resume} -> Process.demonitor(monitor, [:flush])
      {^tag, :cancel} -> cancel_run(ref, monitor)
      {^ref, :cancel} -> cancel_run(ref, monitor)
      {:DOWN, ^monitor, :process, _, _} -> cancel_run(ref, nil)
    end
  end

  defp cancelled?(ref), do: Process.get({__MODULE__, ref}) == :cancelled

  @doc false
  def check_cancellation do
    case Process.get({__MODULE__, :active}) do
      nil ->
        :ok

      ref ->
        receive do
          {^ref, :cancel} ->
            Process.put({__MODULE__, ref}, :cancelled)
            {:error, :cancelled}
        after
          0 -> if cancelled?(ref), do: {:error, :cancelled}, else: :ok
        end
    end
  end

  # Every later emission or progress of this process is a no-op.
  defp cancel_run(ref, monitor) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    Process.put({__MODULE__, ref}, :cancelled)
    throw(:exagent_stream_cancelled)
  end

  defp next(%{owner: owner}) when owner != self(), do: wrong_owner!()
  defp next(%{done: true} = state), do: {:halt, state}

  defp next(state) do
    %{ref: ref, monitor: monitor, guardian: guardian} = state
    send(guardian, {ref, :demand})

    receive do
      {^ref, :element, element} ->
        {[element], state}

      {^ref, :terminal, terminal} ->
        close(state)

        result =
          case terminal do
            {:closed_attempt, capabilities, outcome} ->
              Capabilities.after_run(capabilities, outcome)

            preflight ->
              preflight
          end

        element =
          case result do
            {:ok, value} -> {:result, value}
            {:error, _} = error -> error
          end

        {[element], %{state | done: true}}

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

  defp guard(%{ref: ref, owner: owner, worker: worker} = g) do
    owner_monitor = g.owner_monitor
    worker_monitor = g.worker_monitor

    receive do
      {^ref, :emit, pid, tag, element} ->
        resume_guard(dispatch(%{g | queue: :queue.in({pid, tag, element}, g.queue)}))

      {^ref, :demand} ->
        release(g.delivered)
        resume_guard(dispatch(%{g | delivered: nil, demand: true}))

      {^ref, :progress, pid, progress_ref, result} ->
        send(pid, {ref, :progress_ack, progress_ref})
        guard(%{g | partial: store_progress(g.partial, result)})

      {^ref, :capabilities, capabilities} ->
        guard(%{g | capabilities: capabilities})

      {:EXIT, ^worker, _} ->
        guard(g)

      {^ref, :terminal, terminal} ->
        resume_guard(dispatch(%{g | terminal: terminal}))

      {^ref, :close} ->
        cancel(g)

      {:DOWN, ^owner_monitor, :process, ^owner, _} ->
        cancel(g)

      # Another emitter can still be waiting for demand ahead of the terminal.
      # The worker already handed over its result before exiting.
      {:DOWN, ^worker_monitor, :process, ^worker, _} when not is_nil(g.terminal) ->
        guard(%{g | worker: nil, worker_monitor: nil})

      {:DOWN, ^worker_monitor, :process, ^worker, reason} ->
        if progress = project_progress(g.partial) do
          accounting = UsageCoverage.incomplete(progress.usage)
          partial = Map.merge(%{progress | output: nil, status: :failed}, accounting)

          error = %ExAgent.RunError{
            reason: ExAgent.Retention.reason({:worker_exit, reason}),
            partial: ExAgent.Result.from_terminal(partial)
          }

          # This monitor notification was consumed here; cancellation must not
          # wait for the same DOWN a second time.
          resume_guard(
            dispatch(%{
              g
              | worker: nil,
                worker_monitor: nil,
                terminal: {:closed_attempt, g.capabilities, {:error, error}}
            })
          )
        else
          exit(ExAgent.Retention.reason({:stream_worker_failed, reason}))
        end
    end
  end

  # Keep only the current request's accepted fragments, in checkpoint order.
  # A full checkpoint replaces the provisional response and its fragments.
  defp store_progress({base, prefix}, {nil, update}),
    do: {base, StreamPartial.append(prefix, update, :iodata)}

  defp store_progress(
         {%{model_request_id: id}, prefix},
         {%{model_request_id: id} = base, update}
       ),
       do: {base, StreamPartial.append(prefix, update, :iodata)}

  defp store_progress(_, {base, update}),
    do: {base, StreamPartial.append(StreamPartial.new(), update, :iodata)}

  defp store_progress(_, result), do: result

  defp project_progress({base, prefix}) do
    Result.with_pending_response(base, StreamPartial.response(prefix, base.pending_response))
  end

  defp project_progress(result), do: result

  defp resume_guard(%{terminal: :delivered} = g), do: finished(g)
  defp resume_guard(g), do: guard(g)

  # Deliver the queue head on pending demand. The terminal goes last, once the
  # elements already handed over have been delivered.
  defp dispatch(%{demand: false} = g), do: g

  defp dispatch(%{demand: true} = g) do
    case :queue.out(g.queue) do
      {{:value, {pid, tag, element}}, queue} ->
        send(g.owner, {g.ref, :element, element})
        %{g | queue: queue, delivered: {pid, tag}, demand: false}

      {:empty, _} when g.terminal != nil ->
        send(g.owner, {g.ref, :terminal, g.terminal})
        %{g | demand: false, terminal: :delivered}

      {:empty, _} ->
        g
    end
  end

  defp release(nil), do: :ok
  defp release({pid, tag}), do: send(pid, {tag, :resume})

  # After the terminal only teardown remains. A process that still hands over
  # an element is released as cancelled.
  defp finished(%{ref: ref, worker: worker} = g) do
    owner_monitor = g.owner_monitor
    worker_monitor = g.worker_monitor

    receive do
      {^ref, :close} ->
        cancel(g)

      {:DOWN, ^owner_monitor, :process, _, _} ->
        cancel(g)

      {:DOWN, ^worker_monitor, :process, ^worker, _} ->
        finished(%{g | worker: nil, worker_monitor: nil})

      {^ref, :emit, pid, tag, _} ->
        send(pid, {tag, :cancel})
        finished(g)

      {^ref, :progress, pid, progress_ref, _} ->
        send(pid, {ref, :progress_ack, progress_ref})
        finished(g)

      {^ref, :demand} ->
        finished(g)

      {:EXIT, ^worker, _} ->
        finished(g)
    end
  end

  defp cancel(g) do
    for {pid, tag, _} <- :queue.to_list(g.queue), do: send(pid, {tag, :cancel})

    case g.delivered do
      {pid, tag} -> send(pid, {tag, :cancel})
      nil -> :ok
    end

    stop_worker(g.worker, g.worker_monitor, g.ref)
  end

  defp stop_worker(nil, _, _), do: :ok

  defp stop_worker(worker, monitor, ref) do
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
      {^ref, :element, _} -> flush(ref)
      {^ref, :terminal, _} -> flush(ref)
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
