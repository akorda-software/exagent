defmodule ExAgent.RuntimeTask do
  @moduledoc false

  # Establish the guardian before running user code, even for owner :kill.
  def start(fun) do
    owner = self()

    Task.Supervisor.async_nolink(
      ExAgent.TaskSupervisor,
      fn -> with_owner(owner, fun) end,
      shutdown: :brutal_kill
    )
  end

  # A run can have an absolute deadline farther away than the largest
  # BEAM timer. Always charge elapsed time against the caller's clock.
  @max_timer_ms 4_294_967_295
  def run_until(deadline, fun), do: await(start(fun), deadline)

  defp await(task, deadline) do
    remaining = ExAgent.CallTimeout.remaining(deadline)
    timeout = if remaining == :infinity, do: :infinity, else: min(remaining, @max_timer_ms)

    case Task.yield(task, timeout) do
      nil when timeout != remaining ->
        await(task, deadline)

      nil ->
        # A late reply collected during shutdown cannot grant an admission.
        Task.shutdown(task, :brutal_kill)
        :timeout

      outcome ->
        outcome
    end
  end

  def with_owner(owner, fun) do
    worker = self()
    ready = make_ref()
    spawn_link(fn -> watch(owner, worker, ready) end)

    receive do
      {^ready, :ready} -> fun.()
    end
  end

  defp watch(owner, worker, ready) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)
    send(worker, {ready, :ready})

    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, :process, ^worker, _} -> :ok
    end
  end
end
