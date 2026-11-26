defmodule ExAgent.Conversations.Activation do
  @moduledoc false
  use GenServer
  alias ExAgent.RuntimeTask

  def start_link({name, limit, start}) do
    GenServer.start_link(__MODULE__, {limit, start}, name: name)
  end

  def await(name, key, create, timeout) do
    case Process.whereis(name) do
      nil -> {:error, :unavailable}
      pid -> wait_for_result(pid, key, create, timeout)
    end
  end

  defp wait_for_result(pid, key, create, timeout) do
    tag = make_ref()

    try do
      GenServer.call(pid, {:activate, key, create, tag}, timeout)
    catch
      :exit, {:timeout, _} ->
        GenServer.cast(pid, {:leave, key, tag})
        {:error, :result_unconfirmed}

      :exit, _ ->
        {:error, :result_unconfirmed}
    end
  end

  @impl true
  def init({limit, start}) do
    {:ok, %{limit: limit, start: start, flights: %{}, refs: %{}}}
  end

  @impl true
  def handle_call({:activate, key, create, tag}, from, state) do
    case Map.fetch(state.flights, key) do
      {:ok, _} ->
        {:noreply, add_waiter(state, key, create, tag, from)}

      :error when map_size(state.flights) >= state.limit ->
        {:reply, {:error, :unavailable}, state}

      :error ->
        start = state.start
        state = start_activation(state, key, %{}, fn -> start.(key, create) end)
        {:noreply, add_waiter(state, key, create, tag, from)}
    end
  end

  @impl true
  def handle_cast({:leave, key, tag}, state), do: {:noreply, remove_waiter(state, key, tag)}

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case state.refs do
      %{^ref => {:activation, key}} -> {:noreply, finish_activation(state, key, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case state.refs do
      %{^ref => {:activation, key}} ->
        {:noreply, finish_activation(state, key, {:error, :result_unconfirmed})}

      %{^ref => {:waiter, key, tag}} ->
        {:noreply, remove_waiter(state, key, tag)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp start_activation(state, key, waiters, start) do
    %{ref: ref} = RuntimeTask.start(fn -> run(start) end)

    %{
      state
      | flights: Map.put(state.flights, key, %{ref: ref, waiters: waiters}),
        refs: Map.put(state.refs, ref, {:activation, key})
    }
  end

  defp run(start) do
    start.()
  rescue
    error in ArgumentError -> {:invalid, error}
    error -> {:error, {:start_failed, error}}
  catch
    :exit, _ -> {:error, :result_unconfirmed}
  end

  defp add_waiter(state, key, create, tag, {pid, _} = from) do
    ref = Process.monitor(pid)
    waiter = %{create: create, from: from, ref: ref}
    state = put_in(state, [:flights, key, :waiters, tag], waiter)
    put_in(state.refs[ref], {:waiter, key, tag})
  end

  defp remove_waiter(state, key, tag) do
    case get_in(state, [:flights, key, :waiters, tag]) do
      nil ->
        state

      %{ref: ref} ->
        {_, state} = pop_in(state, [:flights, key, :waiters, tag])
        forget(state, ref)
    end
  end

  defp finish_activation(state, key, result) do
    {flight, state} = pop_in(state.flights[key])
    state = forget(state, flight.ref)
    reply_or_create(result, state, key, flight.waiters)
  end

  defp reply_or_create({:missing, create}, state, key, waiters) do
    {creating, restoring} = Map.split_with(waiters, fn {_, waiter} -> waiter.create end)
    state = reply_to(restoring, {:error, :not_found}, state)

    if map_size(creating) > 0, do: start_activation(state, key, creating, create), else: state
  end

  defp reply_or_create(result, state, _key, waiters), do: reply_to(waiters, result, state)

  defp reply_to(waiters, result, state) do
    Enum.reduce(waiters, state, fn {_, %{ref: ref, from: from}}, state ->
      GenServer.reply(from, result)
      forget(state, ref)
    end)
  end

  defp forget(state, ref) do
    Process.demonitor(ref, [:flush])
    %{state | refs: Map.delete(state.refs, ref)}
  end
end
