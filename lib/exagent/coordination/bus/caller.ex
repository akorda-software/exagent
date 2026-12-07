defmodule ExAgent.Coordination.Bus.Caller do
  @moduledoc false
  alias ExAgent.{CallTimeout, RuntimeTask}

  # A fresh local process isolates each await mailbox and lets the deadline
  # interrupt host code that blocks forever or exits. It dies with its caller
  # and performs no delivery: publishers send admitted signals themselves.
  def run(deadline, fun) do
    owner = self()
    token = make_ref()
    {pid, ref} = spawn_monitor(fn -> exit({token, RuntimeTask.with_owner(owner, fun)}) end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {^token, result}} ->
        if CallTimeout.remaining(deadline) > 0, do: result, else: {:error, :timeout}

      {:DOWN, ^ref, :process, ^pid, _} ->
        {:error, :worker_down}
    after
      CallTimeout.remaining(deadline) ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> {:error, :timeout}
        end
    end
  end
end
