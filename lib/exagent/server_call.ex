defmodule ExAgent.ServerCall do
  @moduledoc false

  alias ExAgent.{CallTimeout, RuntimeTask}

  def read(server, request, timeout), do: call(server, request, timeout, :unavailable)

  def owner(server), do: resolve(server, :infinity, :result_unconfirmed)

  def call(server, request, timeout, unconfirmed) do
    call(server, request, timeout, unconfirmed, CallTimeout.deadline(timeout))
  end

  # A remaining-time function can advance the shared budget at a lookup barrier.
  def call(server, request, timeout, unconfirmed, deadline) do
    with_owner(
      timeout,
      deadline,
      &resolve(server, &1, unconfirmed),
      &call_owner(&1, request, &2),
      unconfirmed
    )
  end

  def stop(lookup, reason, timeout) do
    with_owner(
      timeout,
      CallTimeout.deadline(timeout),
      fn deadline -> bounded_lookup(fn -> lookup.(remaining(deadline)) end, deadline) end,
      &stop_owner(&1, reason, &2),
      :result_unconfirmed
    )
  end

  defp with_owner(timeout, deadline, lookup, dispatch, unconfirmed) do
    # Resolve on the owning node before dispatch. A name can be reassigned
    # between the lookup and the call, so only ever send to the pinned PID.
    with pid when is_pid(pid) and pid != self() <- lookup.(deadline),
         true <- timeout == 0 or remaining(deadline) != 0 do
      try do
        dispatch.(pid, deadline)
      catch
        # An exit, including :noproc, cannot prove that a dispatched command was unread.
        :exit, _ -> {:error, unconfirmed}
      end
    else
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp call_owner(pid, request, deadline) do
    case GenServer.call(pid, request, remaining(deadline)) do
      {:exagent_unread, ^pid} ->
        # Conversations may retry on a new owner once registration is freed.
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          min(CallTimeout.default(), remaining(deadline)) -> Process.demonitor(ref, [:flush])
        end

        {:error, :unavailable}

      reply ->
        reply
    end
  end

  defp stop_owner(pid, reason, deadline) do
    # A system stop can reach a suspended Server. Its OTP acknowledgement
    # precedes cleanup, so wait for both the owner's receipt and its exit.
    ref = :erlang.monitor(:process, pid, [{:alias, :demonitor}])

    try do
      :ok = :sys.terminate(pid, {__MODULE__, :stop, reason, ref}, remaining(deadline))

      receive do
        {__MODULE__, :stopped, ^ref, result} -> await_stop(pid, ref, reason, result, deadline)
        {:DOWN, ^ref, :process, ^pid, _} -> {:error, :result_unconfirmed}
      after
        remaining(deadline) -> {:error, :result_unconfirmed}
      end
    after
      Process.demonitor(ref, [:flush])

      receive do
        {__MODULE__, :stopped, ^ref, _} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp await_stop(pid, ref, reason, result, deadline) do
    receive do
      {:DOWN, ^ref, :process, ^pid, ^reason} -> result
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, :result_unconfirmed}
    after
      remaining(deadline) -> {:error, :result_unconfirmed}
    end
  end

  # A read to a known PID needs no liveness probe. Its address is already
  # pinned and its receipt on either side of dispatch is the same.
  defp resolve(pid, _deadline, :unavailable) when is_pid(pid), do: pid

  defp resolve(server, deadline, _unconfirmed) do
    case whereis(server, deadline) do
      pid when is_pid(pid) and node(pid) == node() ->
        if Process.alive?(pid), do: pid

      pid when is_pid(pid) ->
        if remote(node(pid), :is_process_alive, pid, deadline), do: pid

      {name, target_node} when is_atom(name) and is_atom(target_node) ->
        remote(target_node, :whereis, name, deadline)

      nil ->
        nil
    end
  rescue
    error in ArgumentError ->
      if match?({:via, Registry, _}, server), do: nil, else: reraise(error, __STACKTRACE__)
  catch
    :exit, _ -> nil
  end

  defp whereis({:via, module, _} = server, deadline) when module != Registry,
    do: bounded_lookup(fn -> GenServer.whereis(server) end, deadline)

  defp whereis(server, _deadline), do: GenServer.whereis(server)

  def bounded_lookup(lookup, :infinity), do: lookup.()

  # OTP gives custom registry callbacks no timeout. Bound just the lookup,
  # so cancelling it cannot hide a dispatched command or repeat one.
  def bounded_lookup(lookup, deadline) do
    if remaining(deadline) > 0 do
      task =
        RuntimeTask.start(fn ->
          try do
            {:reply, lookup.()}
          rescue
            error -> {:raise, error, __STACKTRACE__}
          catch
            :exit, _ -> {:reply, nil}
          end
        end)

      case Task.yield(task, remaining(deadline)) do
        {:ok, {:reply, pid}} ->
          pid

        {:ok, {:raise, error, stacktrace}} ->
          reraise error, stacktrace

        nil ->
          Task.shutdown(task, :brutal_kill)
          nil

        {:exit, _} ->
          nil
      end
    end
  catch
    :exit, _ -> nil
  end

  defp remote(target_node, function, arg, deadline) do
    :erpc.call(
      target_node,
      :erlang,
      function,
      [arg],
      min(CallTimeout.default(), remaining(deadline))
    )
  catch
    :error, {:erpc, _} -> nil
  end

  defp remaining(clock) when is_function(clock, 0), do: clock.()
  defp remaining(deadline), do: CallTimeout.remaining(deadline)
end
