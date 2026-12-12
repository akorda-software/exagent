defmodule ExAgent.Conversations.Activation do
  @moduledoc false
  use GenServer
  alias ExAgent.{CallTimeout, RuntimeTask, Server}

  @unconfirmed {:error, :result_unconfirmed}
  @factory_timeout {:error, {:start_failed, :factory_timeout}}
  @capacity {:error, {:start_failed, :activation_capacity}}
  @queue_full {:error, {:start_failed, :activation_queue_full}}

  @pending 0
  @starting 1
  @settled 2
  @cancelled 3

  def start_link({name, partitions, limits, gate, prepare}) do
    GenServer.start_link(__MODULE__, {partitions, limits, gate, prepare}, name: name)
  end

  def draining?(nil), do: false
  def draining?(gate), do: :atomics.get(gate, 1) == 1

  def await(name, key, create, deadline) do
    with pid when is_pid(pid) <- Process.whereis(name),
         timeout when timeout != 0 <- CallTimeout.remaining(deadline) do
      GenServer.call(pid, {:activate, key, create, deadline}, timeout)
    else
      nil -> {:error, :unavailable}
      0 -> @unconfirmed
    end
  catch
    :exit, _ -> @unconfirmed
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init({partitions, limits, gate, prepare}) do
    {:ok,
     Map.merge(Map.new(limits), %{
       partitions: partitions,
       prepare: prepare,
       gate: gate,
       drain_task: nil,
       drain_waiters: %{},
       drain_result: nil,
       flights: %{},
       refs: %{}
     })}
  end

  @impl true
  def handle_call({:activate, key, create, deadline}, from, state) do
    flight = state.flights[key]

    cond do
      draining?(state.gate) ->
        reject(:draining, {:error, :unavailable}, state)

      expired?(deadline) ->
        reject(:wait_timeout, @unconfirmed, state)

      match?(%{operation: :uncertain}, flight) ->
        reject(:start_unconfirmed, @unconfirmed, state)

      flight && map_size(flight.waiters) >= state.max_activation_waiters ->
        reject(:queue_full, @queue_full, state)

      flight ->
        {:noreply, add_waiter(state, key, create, deadline, from)}

      map_size(state.flights) >= state.max_activations ->
        reject(:capacity, @capacity, state)

      true ->
        prepare = state.prepare

        state =
          start_task(state, key, %{}, {:prepare, create}, fn -> prepare.(key) end, %{
            deadline: CallTimeout.deadline(state.factory_timeout)
          })

        {:noreply, add_waiter(state, key, create, deadline, from)}
    end
  end

  def handle_call({:drain, _}, _from, %{drain_result: result} = state) when not is_nil(result),
    do: {:reply, result, state}

  def handle_call({:drain, deadline}, {pid, _} = from, state) do
    partitions = state.partitions
    :atomics.put(state.gate, 1, 1)
    task = state.drain_task || RuntimeTask.start(fn -> drain_owners(partitions) end)

    waiters =
      state.drain_waiters
      |> Map.reject(fn {_, {_, deadline}} -> expired?(deadline) end)
      |> Map.put(pid, {from, deadline})

    {:noreply, %{state | drain_task: task, drain_waiters: waiters}}
  end

  @impl true
  def handle_info({ref, result}, %{drain_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_drain(state, result)}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case state.refs do
      %{^ref => {:task, key}} -> {:noreply, settle(state, key, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{drain_task: %Task{ref: ref}} = state),
    do: {:noreply, finish_drain(state, @unconfirmed)}

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case state.refs do
      %{^ref => {:task, key}} -> {:noreply, settle(state, key, @unconfirmed)}
      %{^ref => {:partition, key}} -> {:noreply, partition_down(state, key)}
      %{^ref => {:waiter, key}} -> {:noreply, remove_waiter(state, key, ref)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:factory_deadline, ref}, state) do
    case state.refs do
      %{^ref => {:task, key}} -> {:noreply, expire_factory(state, key)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:wait_deadline, ref}, state) do
    case state.refs do
      %{^ref => {:waiter, key}} ->
        event(:wait_timeout)
        GenServer.reply(state.flights[key].waiters[ref].from, @unconfirmed)
        {:noreply, remove_waiter(state, key, ref)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:start_settled, key, permit}, state) do
    case state.flights[key] do
      %{operation: :uncertain, permit: ^permit} -> {:noreply, reconcile(state, key)}
      _ -> {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp finish_drain(state, result) do
    for {_, {from, _}} <- state.drain_waiters, do: GenServer.reply(from, result)
    %{state | drain_task: nil, drain_waiters: %{}, drain_result: result}
  end

  defp drain_owners(partitions) do
    for {_, partition, _, _} <- PartitionSupervisor.which_children(partitions),
        is_pid(partition),
        {_, owner, _, _} <- DynamicSupervisor.which_children(partition),
        is_pid(owner) do
      owner
    end
    |> Task.async_stream(&drain_owner/1, ordered: false, timeout: :infinity, max_concurrency: 32)
    |> Enum.reduce(:ok, fn
      {:ok, :ok}, result -> result
      _, _ -> @unconfirmed
    end)
  catch
    :exit, _ -> @unconfirmed
  end

  defp drain_owner(pid) do
    ref = Process.monitor(pid)

    try do
      result = GenServer.call(pid, :conversation_drain, :infinity)

      receive do
        {:DOWN, ^ref, :process, ^pid, {:shutdown, :drained}} -> result
        {:DOWN, ^ref, :process, ^pid, _} -> @unconfirmed
      end
    catch
      :exit, _ -> @unconfirmed
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp start_task(state, key, waiters, operation, work, attrs \\ %{}) do
    task = RuntimeTask.start(fn -> run(work) end)
    deadline = Map.get(attrs, :deadline, :infinity)
    timer = timer({:factory_deadline, task.ref}, deadline)

    flight =
      Map.merge(
        %{
          operation: operation,
          task: task,
          waiters: waiters,
          deadline: deadline,
          timer: timer,
          partition_ref: nil,
          permit: nil
        },
        attrs
      )

    state = put_in(state.flights[key], flight)
    put_in(state.refs[task.ref], {:task, key})
  end

  defp run(work) do
    work.()
  rescue
    error in ArgumentError -> {:invalid, error}
    error -> {:error, {:start_failed, error}}
  catch
    :exit, _ -> @unconfirmed
  end

  defp add_waiter(state, key, create, deadline, {pid, _} = from) do
    ref = Process.monitor(pid)

    waiter = %{
      create: create,
      from: from,
      deadline: deadline,
      timer: timer({:wait_deadline, ref}, deadline)
    }

    state = put_in(state.flights[key].waiters[ref], waiter)
    event(:waiting)
    put_in(state.refs[ref], {:waiter, key})
  end

  defp remove_waiter(state, key, ref) do
    {waiter, state} = pop_in(state.flights[key].waiters[ref])
    forget(state, ref, waiter.timer)
  end

  defp settle(state, key, result) do
    flight = state.flights[key]

    cond do
      expired?(flight.deadline) -> expire_factory(state, key)
      result == @unconfirmed && flight.permit -> lose_start_ack(state, key, flight)
      true -> finish(state, key, result)
    end
  end

  defp expire_factory(state, key) do
    Process.exit(state.flights[key].task.pid, :kill)
    event(:factory_timeout)
    finish(state, key, @factory_timeout)
  end

  defp finish(state, key, result) do
    {flight, state} = pop_in(state.flights[key])
    state = forget(state, flight.partition_ref, nil)
    state = if flight.task, do: forget(state, flight.task.ref, flight.timer), else: state
    continue(result, state, key, flight)
  end

  defp continue({:start, launch}, state, key, %{operation: {:prepare, create}, waiters: waiters}),
    do: start_owner(state, key, waiters, launch, create)

  defp continue({:owner, check}, state, key, %{waiters: waiters}),
    do: start_task(state, key, waiters, :check_owner, check)

  defp continue({:error, :not_found}, state, key, %{
         operation: {:start, launch, false},
         waiters: waiters
       }) do
    {creating, restoring} =
      Map.split_with(waiters, fn {_, waiter} ->
        waiter.create and not expired?(waiter.deadline)
      end)

    state = reply_to(restoring, {:error, :not_found}, state)

    if map_size(creating) > 0,
      do: start_owner(state, key, creating, launch, true),
      else: state
  end

  defp continue(result, state, _key, %{waiters: waiters}), do: reply_to(waiters, result, state)

  defp start_owner(state, key, waiters, launch, create) do
    case partition(state.partitions, key) do
      nil ->
        reply_to(waiters, {:error, :unavailable}, state)

      partition ->
        manager = self()
        gate = state.gate
        permit = :atomics.new(1, [])
        partition_ref = Process.monitor(partition)
        state = put_in(state.refs[partition_ref], {:partition, key})

        start_task(
          state,
          key,
          waiters,
          {:start, launch, create},
          fn ->
            launch.(create, fn spec ->
              spec = %{
                spec
                | start: {__MODULE__, :guarded_start, [permit, manager, key, gate, spec.start]}
              }

              DynamicSupervisor.start_child(partition, spec)
            end)
          end,
          %{partition_ref: partition_ref, permit: permit}
        )
    end
  end

  defp partition(partitions, key) do
    GenServer.whereis({:via, PartitionSupervisor, {partitions, key}})
  rescue
    ArgumentError -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  def guarded_start(permit, manager, key, gate, {Server, :start_link, [opts]}) do
    case :atomics.compare_exchange(permit, 1, @pending, @starting) do
      :ok ->
        try do
          # This check runs inside the partition, just before initialization.
          # After the gate closes, the partition's inventory includes every
          # owner that passed this point before the drain.
          if draining?(gate),
            do: {:error, :unavailable},
            else: Server.start_managed_link(opts, gate)
        after
          :atomics.put(permit, 1, @settled)
          send(manager, {:start_settled, key, permit})
        end

      @cancelled ->
        :ignore
    end
  end

  defp lose_start_ack(state, key, flight) do
    event(:start_unconfirmed)

    # A caller dying does not remove a queued start_child call from the
    # DynamicSupervisor. Disarm it atomically, or retain the reservation
    # until the start callback settles independently of the caller.
    case :atomics.compare_exchange(flight.permit, 1, @pending, @cancelled) do
      @starting ->
        state = reply_to(flight.waiters, @unconfirmed, state)
        state = forget(state, flight.task.ref, flight.timer)
        put_in(state.flights[key], %{flight | operation: :uncertain, task: nil, waiters: %{}})

      _ ->
        finish(state, key, @unconfirmed)
    end
  end

  defp partition_down(state, key) do
    case state.flights[key] do
      %{operation: :uncertain} ->
        reconcile(state, key)

      %{task: task} ->
        Process.exit(task.pid, :kill)
        event(:start_unconfirmed)
        finish(state, key, @unconfirmed)
    end
  end

  defp reconcile(state, key) do
    event(:reconciled)
    finish(state, key, @unconfirmed)
  end

  defp reply_to(waiters, result, state) do
    Enum.reduce(waiters, state, fn {ref, waiter}, state ->
      if expired?(waiter.deadline) do
        event(:wait_timeout)
        GenServer.reply(waiter.from, @unconfirmed)
      else
        GenServer.reply(waiter.from, result)
      end

      forget(state, ref, waiter.timer)
    end)
  end

  defp forget(state, nil, nil), do: state

  defp forget(state, ref, timer) do
    if timer, do: Process.cancel_timer(timer, async: true, info: false)
    Process.demonitor(ref, [:flush])
    %{state | refs: Map.delete(state.refs, ref)}
  end

  defp reject(status, result, state) do
    event(status)
    {:reply, result, state}
  end

  defp event(status),
    do: ExAgent.Telemetry.execute([:conversations, :activation], %{count: 1}, %{status: status})

  defp timer(_, :infinity), do: nil
  defp timer(message, deadline), do: Process.send_after(self(), message, deadline, abs: true)

  defp expired?(deadline), do: CallTimeout.remaining(deadline) == 0
end
