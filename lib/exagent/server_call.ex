defmodule ExAgent.ServerCall do
  @moduledoc false

  def read(server, request, timeout), do: call(server, request, timeout, :unavailable)

  def owner(server), do: resolve(server, :infinity, :result_unconfirmed)

  def call(server, request, timeout, unconfirmed) do
    deadline = if timeout == :infinity, do: :infinity, else: now() + timeout

    # Resolve on the owning node before dispatch. A name can be reassigned
    # between the lookup and the call, so only ever send to the pinned PID.
    with pid when is_pid(pid) and pid != self() <- resolve(server, deadline, unconfirmed) do
      case GenServer.call(pid, request, remaining(deadline)) do
        {:exagent_unread, ^pid} ->
          # Conversations may retry on a new owner once registration is freed.
          ref = Process.monitor(pid)

          receive do
            {:DOWN, ^ref, :process, ^pid, _} -> :ok
          after
            min(5_000, remaining(deadline)) -> Process.demonitor(ref, [:flush])
          end

          {:error, :unavailable}

        reply ->
          reply
      end
    else
      _ -> {:error, :unavailable}
    end
  catch
    # No exit reason (including :noproc and orderly shutdown) proves the
    # request was unread once dispatch began.
    :exit, _ -> {:error, unconfirmed}
  end

  # A read to a known PID needs no liveness probe. Its address is already
  # pinned and its receipt on either side of dispatch is the same.
  defp resolve(pid, _deadline, :unavailable) when is_pid(pid), do: pid

  defp resolve(server, deadline, _unconfirmed) do
    case GenServer.whereis(server) do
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

  defp remote(target_node, function, arg, deadline) do
    :erpc.call(target_node, :erlang, function, [arg], min(5_000, remaining(deadline)))
  catch
    :error, {:erpc, _} -> nil
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(0, deadline - now())
end
