defmodule ExAgent.UsageLimits.Budget.Postgres.Admission do
  @moduledoc false
  use GenServer

  alias ExAgent.CallTimeout

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def run(server, key, capacity, deadline, failure, operation) do
    ticket = make_ref()

    try do
      with :ok <-
             GenServer.call(
               server,
               {:acquire, key, capacity, ticket, deadline},
               CallTimeout.remaining(deadline)
             ),
           true <- CallTimeout.remaining(deadline) > 0 do
        operation.()
      else
        _ -> failure
      end
    catch
      :exit, _ -> failure
    after
      GenServer.cast(server, {:release, ticket})
    end
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init(:ok), do: {:ok, %{slots: %{}, tickets: %{}, monitors: %{}}}

  @impl true
  def handle_call({:acquire, key, capacity, ticket, deadline}, {caller, _} = from, state) do
    if CallTimeout.remaining(deadline) == 0 do
      {:reply, :expired, state}
    else
      monitor = Process.monitor(caller)
      {used, waiters} = Map.get(state.slots, key, {0, :queue.new()})
      state = put_in(state.monitors[monitor], ticket)

      if used < capacity do
        state = put_in(state.tickets[ticket], {key, monitor, :active})
        {:reply, :ok, put_in(state.slots[key], {used + 1, waiters})}
      else
        state = put_in(state.tickets[ticket], {key, monitor, :waiting})
        waiters = :queue.in({ticket, from, deadline}, waiters)
        {:noreply, put_in(state.slots[key], {used, waiters})}
      end
    end
  end

  @impl true
  def handle_cast({:release, ticket}, state), do: {:noreply, release(state, ticket)}

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, state),
    do: {:noreply, release(state, state.monitors[monitor])}

  defp release(state, ticket) do
    case Map.pop(state.tickets, ticket) do
      {nil, _} ->
        state

      {{key, monitor, status}, tickets} ->
        Process.demonitor(monitor, [:flush])
        state = %{state | tickets: tickets, monitors: Map.delete(state.monitors, monitor)}
        {used, waiters} = state.slots[key]

        case status do
          :active -> advance(state, key, used - 1, waiters)
          :waiting -> put_in(state.slots[key], {used, drop(waiters, ticket)})
        end
    end
  end

  defp drop(waiters, ticket) do
    :queue.filter(fn {other, _, _} -> other != ticket end, waiters)
  end

  defp advance(state, key, used, waiters) do
    case :queue.out(waiters) do
      {{:value, {ticket, from, deadline}}, rest} ->
        {^key, monitor, :waiting} = state.tickets[ticket]

        if CallTimeout.remaining(deadline) > 0 do
          GenServer.reply(from, :ok)
          state = put_in(state.tickets[ticket], {key, monitor, :active})
          put_in(state.slots[key], {used + 1, rest})
        else
          GenServer.reply(from, :expired)
          Process.demonitor(monitor, [:flush])
          state = update_in(state.tickets, &Map.delete(&1, ticket))
          state = update_in(state.monitors, &Map.delete(&1, monitor))
          advance(state, key, used, rest)
        end

      {:empty, _} when used == 0 ->
        update_in(state.slots, &Map.delete(&1, key))

      {:empty, _} ->
        put_in(state.slots[key], {used, waiters})
    end
  end
end
