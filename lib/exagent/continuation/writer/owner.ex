defmodule ExAgent.Continuation.Writer.Owner do
  @moduledoc false

  alias ExAgent.Continuation.Frame

  alias ExAgent.Continuation.Writer.Structural

  def call(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    :exit, _ -> {:error, :continuation_owner_lost}
  end

  def worker_down(s, ref, pid) do
    workers =
      Map.new(s.workers, fn {identity, worker} ->
        {identity,
         if(worker.monitor == ref and worker.pid == pid,
           do: Map.put(worker, :down, true),
           else: worker
         )}
      end)
      |> Map.reject(fn {_, w} -> w.done and w.down end)

    s = %{s | workers: workers}

    {ready, waiting} =
      Enum.split_with(s.drain_waiters, fn {_, id} ->
        drained10(s, id) != :waiting
      end)

    Enum.each(ready, fn {from, id} ->
      GenServer.reply(from, drained10(s, id))
    end)

    {:noreply, %{s | drain_waiters: waiting}}
  end

  def terminate(s) do
    Enum.each(s.workers, fn {_, w} ->
      if not w.down, do: Process.exit(w.pid, :kill)
    end)
  end

  def worker_begin(s, run, role, call_id, pid) do
    root = Structural.root10(s)

    identity =
      {s.record["execution"]["attempt_id"], run.run_id, run.model_request_id, call_id, role}

    batch =
      root["tool_batches"][
        ExAgent.Continuation.ToolEvidence.key(run.run_id, run.model_request_id)
      ]

    branch? =
      root["frame_version"] == 11 and role == :branch and is_nil(call_id) and
        String.starts_with?(run.run_id, "branch:") and
        String.replace_prefix(run.run_id, "branch:", "") in root["flow"]["selected"]

    branch_count = Enum.count(s.workers, fn {{_, _, _, _, role}, _} -> role == :branch end)

    with true <- root["frame_version"] in [10, 11] and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         true <- root["frontier"]["state"] in ~w(open draining),
         nil <- root["frontier"]["fatal"],
         true <- branch? or (is_map(batch) and is_nil(batch["consumption"])),
         true <-
           (branch? and branch_count < root["binding"]["max_concurrency"]) or
             (role == :producer and is_nil(call_id)) or
             (role == :tool and Map.has_key?(batch["calls"], call_id)),
         false <- Map.has_key?(s.workers, identity) do
      worker = %{pid: pid, monitor: Process.monitor(pid), done: false, down: false}
      {:reply, {:ok, identity}, %{s | workers: Map.put(s.workers, identity, worker)}}
    else
      _ -> {:reply, {:error, :continuation_worker_admission_closed}, s}
    end
  end

  def worker_done(s, identity, pid) do
    case s.workers[identity] do
      %{pid: ^pid, down: false} = worker ->
        {:reply, :ok, %{s | workers: Map.put(s.workers, identity, %{worker | done: true})}}

      _ ->
        {:reply, {:error, :invalid_continuation_worker}, s}
    end
  end

  def drain_node(s, id, from) do
    case drained10(s, id) do
      :waiting -> {:noreply, %{s | drain_waiters: [{from, id} | s.drain_waiters]}}
      reply -> {:reply, reply, s}
    end
  end

  def drained10(s, id) do
    own = Enum.filter(s.workers, fn {{_, run, _, _, _}, _} -> worker_in_node?(s, id, run) end)

    cond do
      own == [] -> :ok
      Enum.any?(own, fn {_, w} -> w.down end) -> {:error, :unconfirmed_continuation_worker}
      true -> :waiting
    end
  end

  defp worker_in_node?(_s, id, id), do: true

  defp worker_in_node?(s, "branch:" <> branch, run),
    do: Frame.branch_id11(Structural.root10(s), run) == branch

  defp worker_in_node?(_, _, _), do: false
end
