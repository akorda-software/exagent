defmodule ExAgent.ServerCall do
  @moduledoc false

  def read(server, request, timeout), do: call(server, request, timeout, :unavailable)

  def call(server, request, timeout, unconfirmed) do
    invoke(server, request, timeout, unconfirmed, false)
  end

  # Only ExAgent.Server acknowledges every request it read before these exits.
  def conversation(server, request, timeout, unconfirmed) do
    invoke(server, request, timeout, unconfirmed, true)
  end

  defp invoke(server, request, timeout, unconfirmed, conversation?) do
    # Pin the owner before dispatch: a registered name can be reassigned.
    case resolve(server) do
      target when is_nil(target) or target == self() ->
        {:error, :unavailable}

      pid when is_pid(pid) and node(pid) == node() and unconfirmed != :unavailable ->
        if Process.alive?(pid),
          do: GenServer.call(pid, request, timeout),
          else: {:error, :unavailable}

      target ->
        GenServer.call(target, request, timeout)
    end
  catch
    :exit, {{:shutdown, reason}, {GenServer, :call, _}}
    when conversation? and reason in [:idle, :superseded, :stopped] ->
      {:error, :unavailable}

    :exit, _ ->
      # Even :noproc can be the owner's exit reason after it read the call.
      {:error, unconfirmed}
  end

  defp resolve(server) do
    GenServer.whereis(server)
  rescue
    error in ArgumentError ->
      # A missing Registry has no lookup tables.
      if match?({:via, Registry, _}, server), do: nil, else: reraise(error, __STACKTRACE__)
  catch
    :exit, _ -> nil
  end
end
