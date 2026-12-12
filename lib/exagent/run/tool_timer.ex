defmodule ExAgent.Run.ToolTimer do
  @moduledoc false
  alias ExAgent.CallTimeout
  require CallTimeout

  # The batch owner grants a dispatch and the timer expires the admission
  # through the same cell. A timer callback can already be in flight when
  # cancelled. It must never kill a worker in the next phase.
  @admission 0
  @effect 1
  @expired 2
  @done 3

  def new, do: :atomics.new(1, [])

  # Task.async_stream starts a relative timer for each worker, potentially
  # much later than the calculation of the batch limit. Above the ordinary
  # timeout range, arm the same backstop in the worker at its actual start.
  def backstop(ms) when CallTimeout.is_finite_timeout(ms), do: {ms, :infinity}
  def backstop(ms), do: {:infinity, ms}

  def arm(_status, _phase, :infinity), do: nil

  def arm(status, phase, remaining) do
    case CallTimeout.timer_deadline(remaining) do
      :infinity -> nil
      at -> arm_at(status, phase_id(phase), at)
    end
  end

  defp arm_at(status, expected, at) do
    worker = self()

    # A worker killed by a heap limit or cancellation cannot run its after
    # clause. A PID-bound timer goes away with its watcher even in that case.
    watcher = spawn(fn -> watch(worker, status, expected) end)
    {watcher, :erlang.start_timer(at, watcher, :expire, abs: true)}
  end

  defp watch(worker, status, expected) do
    ref = Process.monitor(worker)

    receive do
      {:cancel, ^worker} -> :ok
      {:DOWN, ^ref, :process, ^worker, _} -> :ok
      {:timeout, _, :expire} -> expire(worker, status, expected)
    end
  end

  def grant?(worker, status, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      Process.alive?(worker) and :atomics.compare_exchange(status, 1, @admission, @effect) == :ok
    else
      expire(worker, status, @admission)
      false
    end
  end

  def finish(status, phase, timer) do
    :atomics.compare_exchange(status, 1, phase_id(phase), @done)
    cancel(timer)
  end

  def cancel(nil), do: :ok
  def cancel({watcher, _timer}), do: send(watcher, {:cancel, self()})

  def exit_reason(status),
    do: if(:atomics.get(status, 1) == @expired, do: :timeout, else: :killed)

  defp expire(worker, status, :batch) do
    # A grant can only move admission forward to effect between these checks.
    expire(worker, status, @admission)
    expire(worker, status, @effect)
  end

  defp expire(worker, status, expected) do
    if Process.alive?(worker) and :atomics.compare_exchange(status, 1, expected, @expired) == :ok do
      Process.exit(worker, :kill)
    end
  end

  defp phase_id(:admission), do: @admission
  defp phase_id(:effect), do: @effect
  defp phase_id(:batch), do: :batch
end
