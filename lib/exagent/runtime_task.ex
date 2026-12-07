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
