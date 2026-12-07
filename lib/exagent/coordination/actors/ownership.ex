defmodule ExAgent.Coordination.Actors.Ownership do
  @moduledoc false
  use GenServer

  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.{Ingress, Lifecycle}

  def start_link(runtime), do: GenServer.start_link(__MODULE__, runtime, name: name(runtime))

  def register(runtime, id, callback, parent, activation),
    do:
      GenServer.call(
        name(runtime),
        {:register, self(), key(runtime, id), callback, parent, activation}
      )

  def stop_target(runtime, id), do: GenServer.call(name(runtime), {:stop_target, runtime, id})

  def observe(runtime, ids, timeout),
    do: GenServer.call(name(runtime), {:observe, runtime, ids}, timeout)

  def stop_observed(runtime, id, observed, deadline),
    do:
      GenServer.call(
        name(runtime),
        {:stop_observed, runtime, id, observed, deadline},
        ExAgent.CallTimeout.remaining(deadline)
      )

  # Retires an unadopted root that the calling process itself activated.
  def withdraw(runtime, id, pid, deadline),
    do:
      GenServer.call(
        name(runtime),
        {:withdraw, key(runtime, id), pid, self()},
        ExAgent.CallTimeout.remaining(deadline)
      )

  def retire(runtime, id, pid \\ self()) do
    GenServer.call(name(runtime), {:retire, key(runtime, id), pid})
  catch
    :exit, _ -> :ok
  end

  def reserve(runtime, id, owner),
    do: GenServer.call(name(runtime), {:reserve, key(runtime, id), owner})

  def release(runtime, id),
    do: GenServer.call(name(runtime), {:release, key(runtime, id), self()})

  def detach(runtime), do: GenServer.call(name(runtime), {:detach, self()})
  def adopt(runtime, pid, parent), do: GenServer.call(name(runtime), {:adopt, pid, parent})
  def close(runtime), do: GenServer.call(name(runtime), {:close, self()})
  def open(runtime), do: GenServer.call(name(runtime), {:open, self()})

  def closing?(runtime, pid) when is_pid(pid) do
    case Registry.lookup(runtime.registry, :ownership) do
      [{_, table}] when not is_nil(table) ->
        try do
          :ets.member(table, pid)
        rescue
          ArgumentError -> false
        end

      _ ->
        false
    end
  end

  def closing?(_runtime, _pid), do: false

  def reserve_job(runtime, id, incarnation, tag, token, job_id, watcher, jobs_pid) do
    GenServer.call(
      name(runtime),
      {:reserve_job, self(), key(runtime, id), incarnation, {tag, token}, job_id, watcher,
       jobs_pid, runtime.max_pending}
    )
  end

  def release_job(runtime, id, incarnation, token) do
    GenServer.call(name(runtime), {:release_job, key(runtime, id), incarnation, token})
  catch
    :exit, _ -> :ok
  end

  # The job task enrolls before entering host code. Even admission that was
  # unconfirmed or raced with retirement must pass this generation check.
  def bind_execution(runtime, id, incarnation, token, execution) do
    GenServer.call(
      name(runtime),
      {:bind_execution, key(runtime, id), incarnation, token, execution},
      :infinity
    )
  catch
    :exit, _ -> :actor_stopped
  end

  # This is an internal handoff of admitted work, with one slot per token.
  def deliver_job(runtime, id, incarnation, token, request) do
    GenServer.call(
      name(runtime),
      {:deliver_job, key(runtime, id), incarnation, token, request},
      :infinity
    )
  end

  def activate(runtime, id, callback, input) do
    GenServer.call(name(runtime), {:activate, runtime, id, callback, input}, runtime.timeout)
  catch
    :exit, _ -> {:error, :activation_unconfirmed}
  end

  def activate(runtime, id, callback, input, config, client) do
    deadline = ExAgent.CallTimeout.deadline(runtime.timeout)

    GenServer.call(
      name(runtime),
      {:activate, runtime, id, callback, input, config, client, deadline},
      runtime.timeout
    )
  catch
    :exit, _ -> {:error, :activation_unconfirmed}
  end

  defp name(runtime), do: {:via, Registry, {runtime.registry, :ownership}}
  defp key(runtime, id), do: {runtime.partition, id}

  @impl GenServer
  def init(runtime) do
    Process.flag(:trap_exit, true)
    closing_table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
    Registry.update_value(runtime.registry, :ownership, fn _ -> closing_table end)

    {:ok,
     %{
       closing_table: closing_table,
       actors: %{},
       owners: %{},
       incarnations: %{},
       job_watchers: %{},
       deliveries: :gen_server.reqids_new(),
       restart_limits: %{},
       queued: %{},
       flights: %{},
       refs: %{}
     }}
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl GenServer
  def terminate(_reason, state) do
    # A crash gap can still have jobs while there is no actor to run its
    # terminate callback. Shutting down the runtime retires those identities.
    Enum.each(state.incarnations, fn {key, entry} -> retire_incarnation(state, key, entry.pid) end)

    :ok
  end

  @impl GenServer
  def handle_call({:activate, runtime, id, callback, input}, from, state) do
    handle_call({:activate, runtime, id, callback, input, %Lifecycle{}, nil, nil}, from, state)
  end

  def handle_call(
        {:activate, runtime, id, callback, input, config, client, deadline},
        from,
        state
      ) do
    key = key(runtime, id)
    waiter = {from, client, deadline}

    case state.flights do
      %{^key => %{root: %{config: other}}} when other != config ->
        {:reply, {:error, {:conflict, :lifecycle}}, state}

      %{^key => %{waiters: waiters}} when length(waiters) >= 32 ->
        {:reply, {:error, :busy}, state}

      %{^key => _} ->
        {:noreply, update_in(state.flights[key].waiters, &[waiter | &1])}

      _ ->
        root = %{
          runtime: runtime,
          id: id,
          callback: callback,
          input: input,
          config: config,
          restarts: [],
          recovery: false
        }

        activate_key(key, root, waiter, state)
    end
  end

  def handle_call({:register, pid, key, callback, parent, activation}, _from, state) do
    owner = parent && parent.pid

    with :ok <- authorize_registration(state, key, activation),
         true <- Map.get(state.owners, key) == owner do
      Process.monitor(pid)
      restart_spec = if parent, do: Map.fetch!(parent, :restart_spec), else: %{}
      {incarnation, state} = assign_incarnation(state, key, pid)
      config = if activation, do: activation.config, else: %Lifecycle{}
      root = if config.restart == :transient, do: state.flights[key].root
      starter = activation && state.flights[key].starter
      state = if activation, do: put_in(state.flights[key].pid, pid), else: state

      actor = %{
        key: key,
        incarnation: incarnation,
        parent: owner,
        tag: parent && parent.tag,
        restart_spec: restart_spec,
        callback: callback,
        config: config,
        root: root,
        starter: starter
      }

      {:reply, {:ok, incarnation}, put_in(state.actors[pid], actor)}
    else
      false -> {:reply, {:error, :owned_by_parent}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:observe, runtime, ids}, _from, state) do
    {:reply, Map.new(ids, &{&1, observe_actor(state, runtime, &1)}), state}
  end

  def handle_call({:stop_observed, runtime, id, observed, deadline}, {caller, _} = from, state) do
    if Ingress.valid?(caller, deadline) and
         same_owner?(observe_actor(state, runtime, id), observed) do
      handle_call({:stop_target, runtime, id}, from, state)
    else
      {:reply, {:error, :observation_changed}, state}
    end
  end

  def handle_call({:stop_target, runtime, id}, _from, state) do
    key = key(runtime, id)
    pid = get_in(state, [:incarnations, key, :pid]) || Actors.whereis(runtime, id)
    flight = state.flights[key]

    state =
      if flight do
        Task.shutdown(flight.task, :brutal_kill)
        settle(state, flight.task.ref, {:error, :not_found}, false)
      else
        state
      end

    cond do
      is_map_key(state.actors, pid) ->
        :ets.insert(state.closing_table, {pid, true})
        state = retire_incarnation(state, key, pid)
        result = if Process.alive?(pid), do: {:ok, pid}, else: :ok
        {:reply, result, put_in(state.actors[pid].root, nil)}

      flight ->
        {:reply, :ok, retire_incarnation(state, key, nil)}

      is_map_key(state.queued, key) ->
        {:reply, :ok,
         retire_incarnation(%{state | queued: Map.delete(state.queued, key)}, key, nil)}

      limit = state.restart_limits[key] ->
        :erlang.cancel_timer(limit)

        {:reply, :ok,
         retire_incarnation(
           %{state | restart_limits: Map.delete(state.restart_limits, key)},
           key,
           nil
         )}

      # A crashed actor's identity still holding pending job deliveries.
      is_map_key(state.incarnations, key) ->
        {:reply, :ok, retire_incarnation(state, key, nil)}

      true ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:withdraw, key, pid, caller}, _from, state) do
    case state.actors[pid] do
      %{key: ^key, parent: nil, starter: ^caller, incarnation: incarnation} ->
        case state.incarnations[key] do
          %{id: ^incarnation, pid: ^pid} ->
            :ets.insert(state.closing_table, {pid, true})
            state = retire_incarnation(state, key, pid)
            {:reply, {:ok, pid}, put_in(state.actors[pid].root, nil)}

          _ ->
            {:reply, {:error, :incarnation_changed}, state}
        end

      _ ->
        {:reply, {:error, :not_withdrawable}, state}
    end
  end

  def handle_call({:retire, key, pid}, _from, state) do
    {:reply, :ok, retire_incarnation(state, key, pid)}
  end

  def handle_call({:reserve, key, owner}, _from, state) do
    current = Map.get(state.owners, key)

    cond do
      not Process.alive?(owner) -> {:reply, {:error, :parent_gone}, state}
      current in [nil, owner] -> {:reply, :ok, put_in(state.owners[key], owner)}
      true -> {:reply, {:error, :owned_by_parent}, state}
    end
  end

  def handle_call({:release, key, owner}, _from, state),
    do: {:reply, :ok, drop_owner(state, key, owner)}

  def handle_call({:detach, pid}, _from, state) do
    %{key: key, parent: parent} = Map.fetch!(state.actors, pid)
    state = put_in(state.actors[pid].parent, nil)
    {:reply, :ok, drop_owner(state, key, parent)}
  end

  def handle_call({:adopt, pid, %{pid: owner} = parent}, _from, state) do
    result =
      cond do
        not Process.alive?(owner) -> {:error, :parent_gone}
        closing_pid?(state, pid) -> {:error, :hibernating}
        true -> can_adopt(state, pid, owner)
      end

    case result do
      {:ok, key, restart_spec} ->
        # Send from this authority so a dead adopter cannot strand its claim.
        GenServer.cast(pid, {:attach, parent})
        state = update_in(state.actors[pid], &%{&1 | parent: owner, tag: parent.tag})
        {:reply, {:ok, restart_spec}, put_in(state.owners[key], owner)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:close, pid}, _from, state) do
    %{key: key, incarnation: incarnation, parent: parent} = Map.fetch!(state.actors, pid)

    cond do
      parent ->
        {:reply, {:error, :actor_is_attached}, state}

      has_pending_jobs?(state, key, incarnation) ->
        {:reply, {:error, :jobs_pending}, state}

      true ->
        :ets.insert(state.closing_table, {pid, true})
        {:reply, :ok, state}
    end
  end

  def handle_call(
        {:reserve_job, actor_pid, key, incarnation, {tag, token}, job_id, watcher, jobs_pid,
         limit},
        _from,
        state
      ) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{id: ^incarnation, pid: ^actor_pid, jobs: jobs} = entry} ->
        cond do
          closing_pid?(state, actor_pid) ->
            {:reply, {:error, :hibernating}, state}

          map_size(jobs) >= limit ->
            {:reply, {:error, :busy}, state}

          Enum.any?(jobs, fn {_, info} -> info.job_id == job_id end) ->
            {:reply, {:error, :job_id_in_use}, state}

          not Process.alive?(watcher) ->
            {:reply, {:error, {:delivery_unconfirmed, :watcher_down}}, state}

          true ->
            monitor = Process.monitor(watcher)

            job_entry = %{
              job_id: job_id,
              tag: tag,
              watcher: watcher,
              monitor: monitor,
              store: jobs_pid
            }

            entry = %{entry | jobs: Map.put(jobs, token, job_entry)}

            state =
              state
              |> put_in([:incarnations, key], entry)
              |> put_in([:job_watchers, monitor], {key, incarnation, token})

            {:reply, :ok, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call(
        {:bind_execution, key, incarnation, token, {pid, _} = execution},
        {pid, _},
        state
      ) do
    case state.incarnations[key] do
      %{id: ^incarnation, jobs: %{^token => _}} ->
        ref = Process.monitor(pid, tag: {:execution_down, key, incarnation, token})
        {:reply, :ok, put_in(state.incarnations[key].executions[token], {execution, ref})}

      _ ->
        {:reply, :actor_stopped, state}
    end
  end

  def handle_call({:release_job, key, incarnation, token}, _from, state) do
    {:reply, :ok, drop_job(state, key, incarnation, token)}
  end

  def handle_call({:deliver_job, key, incarnation, token, request}, {watcher, _}, state) do
    case state.incarnations do
      %{^key => %{id: ^incarnation, pid: pid, jobs: %{^token => %{watcher: ^watcher} = job}}} ->
        if is_pid(pid) and Process.alive?(pid) do
          # Transfer the reservation from the watcher to one monitored OTP request.
          # The watcher can now exit; only the actor's receipt or death settles it.
          label = {key, incarnation, token, job.job_id}
          deliveries = :gen_server.send_request(pid, request, label, state.deliveries)
          state = unwatch(state, job)
          state = put_in(state.incarnations[key].jobs[token], %{job_id: job.job_id})
          {:reply, :ok, %{state | deliveries: deliveries}}
        else
          {:reply, {:error, :undelivered}, drop_job(state, key, incarnation, token)}
        end

      _ ->
        {:reply, {:error, :actor_stopped}, state}
    end
  end

  def handle_call({:open, pid}, _from, state) do
    :ets.delete(state.closing_table, pid)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info(message, state) do
    case :gen_server.check_response(message, state.deliveries, true) do
      {response, {{partition, id} = key, incarnation, token, job_id}, deliveries} ->
        state = drop_job(state, key, incarnation, token)
        emit_job_stop(partition, id, job_id, delivery_outcome(response))
        {:noreply, %{state | deliveries: deliveries}}

      other when other in [:no_request, :no_reply] ->
        handle_owner_message(message, state)
    end
  end

  defp delivery_outcome({:reply, outcome}), do: outcome

  defp delivery_outcome({:error, {reason, _pid}}) do
    if normal_exit?(reason), do: :actor_stopped, else: :undelivered
  end

  def emit_job_stop(partition, id, job_id, outcome) do
    ExAgent.Telemetry.execute([:actor, :job_stop], %{count: 1}, %{
      actor_id: id,
      partition: partition,
      job_id: job_id,
      outcome: outcome
    })
  end

  defp handle_owner_message({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, settle(state, ref, result)}
  end

  defp handle_owner_message({:activation_deadline, ref}, state) do
    case Map.fetch(state.refs, ref) do
      {:ok, key} ->
        result =
          case Task.shutdown(state.flights[key].task, :brutal_kill) do
            {:ok, outcome} -> outcome
            _ -> {:error, :activation_unconfirmed}
          end

        {:noreply, settle(state, ref, result)}

      :error ->
        {:noreply, state}
    end
  end

  defp handle_owner_message({:timeout, timer, {:restart_limit, key}}, state) do
    if state.restart_limits[key] == timer,
      do: {:noreply, %{state | restart_limits: Map.delete(state.restart_limits, key)}},
      else: {:noreply, state}
  end

  defp handle_owner_message(
         {{:execution_down, key, incarnation, token}, _, :process, _, _},
         state
       ) do
    case state.incarnations[key] do
      %{id: ^incarnation} = entry ->
        entry = %{entry | executions: Map.delete(entry.executions, token)}
        {:noreply, keep_incarnation(state, key, entry)}

      _ ->
        {:noreply, state}
    end
  end

  defp handle_owner_message({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      Map.has_key?(state.refs, ref) ->
        callback = state.flights[state.refs[ref]].root.callback
        {:noreply, settle(state, ref, {:error, Actors.start_failure(callback, reason)})}

      Map.has_key?(state.job_watchers, ref) ->
        {key, incarnation, token} = Map.fetch!(state.job_watchers, ref)
        {:noreply, lose_watcher(state, key, incarnation, token, reason)}

      true ->
        {:noreply, actor_down(state, pid, reason)}
    end
  end

  # A watcher that exits normally has already released or handed off its job.
  # A killed or crashed one leaves the result unknown, which is never success.
  defp lose_watcher(state, {partition, id} = key, incarnation, token, reason) do
    with false <- normal_exit?(reason),
         %{id: ^incarnation, pid: pid, jobs: %{^token => %{job_id: job_id, tag: tag}}} <-
           state.incarnations[key] do
      if is_pid(pid),
        do: send(pid, {:directive_rejected, {:job, tag}, {:result_unconfirmed, job_id}})

      emit_job_stop(partition, id, job_id, :unconfirmed)
    end

    drop_job(state, key, incarnation, token)
  end

  defp assign_incarnation(state, key, pid) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{id: incarnation, pid: nil} = entry} ->
        {incarnation, put_in(state.incarnations[key], %{entry | pid: pid})}

      _ ->
        incarnation = make_ref()
        entry = %{id: incarnation, pid: pid, jobs: %{}, executions: %{}}
        {incarnation, put_in(state.incarnations[key], entry)}
    end
  end

  defp actor_down(state, pid, reason) do
    :ets.delete(state.closing_table, pid)
    {actor, actors} = Map.pop(state.actors, pid)

    state = %{
      state
      | actors: actors,
        owners: Map.reject(state.owners, fn {_, owner} -> owner == pid end)
    }

    case actor do
      %{key: key, incarnation: incarnation, root: root, parent: parent} ->
        state = handle_incarnation_exit(state, key, incarnation, pid, reason)

        if root && is_nil(parent) && !normal_exit?(reason) do
          # A new actor may crash before its activation task has returned.
          state =
            case state.flights[key] do
              nil -> state
              flight -> settle(state, flight.task.ref, {:error, :activation_unconfirmed}, false)
            end

          restart(key, root, state)
        else
          state
        end

      nil ->
        state
    end
  end

  defp handle_incarnation_exit(state, key, incarnation, pid, reason) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{id: ^incarnation, pid: ^pid} = entry} ->
        if normal_exit?(reason),
          do: retire_incarnation(state, key, pid),
          else: keep_incarnation(state, key, %{entry | pid: nil})

      _ ->
        state
    end
  end

  defp retire_incarnation(state, key, pid) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{pid: ^pid, jobs: jobs, executions: executions, id: incarnation}} ->
        # Stop exact enrolled executions, independently of job ID reuse,
        # Jobs.wait readers, watcher loss, or a suspended Jobs server.
        Enum.each(executions, fn {_, {execution, _}} ->
          ExAgent.Jobs.retire_execution(execution)
        end)

        Enum.each(executions, fn {token, {_, ref}} ->
          receive do
            {{:execution_down, ^key, ^incarnation, ^token}, ^ref, :process, _, _} -> :ok
          end
        end)

        state =
          Enum.reduce(jobs, state, fn
            {token, %{watcher: watcher} = job}, acc ->
              send(job.store, {:retire_queued_job, job.job_id, token})
              send(watcher, {:incarnation_retired, token})
              unwatch(acc, job)

            {_token, _delivery}, acc ->
              acc
          end)

        %{state | incarnations: Map.delete(state.incarnations, key)}

      _ ->
        state
    end
  end

  defp drop_job(state, key, incarnation, token) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{id: ^incarnation, jobs: jobs} = entry} ->
        case Map.pop(jobs, token) do
          {nil, _} ->
            state

          {job, rest} ->
            state = unwatch(state, job)

            if map_size(rest) == 0 and is_pid(entry.pid) and
                 match?(
                   %{config: %{idle_timeout: ms}} when is_integer(ms),
                   state.actors[entry.pid]
                 ) do
              send(entry.pid, :actor_jobs_drained)
            end

            keep_incarnation(state, key, %{entry | jobs: rest})
        end

      _ ->
        state
    end
  end

  defp keep_incarnation(state, key, %{pid: nil, jobs: jobs, executions: executions})
       when map_size(jobs) == 0 and map_size(executions) == 0,
       do: %{state | incarnations: Map.delete(state.incarnations, key)}

  defp keep_incarnation(state, key, entry), do: put_in(state.incarnations[key], entry)

  defp unwatch(state, %{monitor: monitor}) do
    Process.demonitor(monitor, [:flush])
    %{state | job_watchers: Map.delete(state.job_watchers, monitor)}
  end

  defp unwatch(state, _delivery), do: state

  defp has_pending_jobs?(state, key, incarnation) do
    case Map.fetch(state.incarnations, key) do
      {:ok, %{id: ^incarnation, jobs: jobs}} -> map_size(jobs) > 0
      _ -> false
    end
  end

  defp closing_pid?(state, pid) when is_pid(pid), do: :ets.member(state.closing_table, pid)
  defp closing_pid?(_state, _pid), do: false

  defp normal_exit?(:normal), do: true
  defp normal_exit?(:shutdown), do: true
  defp normal_exit?({:shutdown, _}), do: true
  defp normal_exit?(_), do: false

  defp authorize_registration(state, key, nil) do
    cond do
      is_map_key(state.restart_limits, key) -> {:error, :restart_limit}
      is_map_key(state.flights, key) or is_map_key(state.queued, key) -> {:error, :busy}
      get_in(state, [:incarnations, key, :pid]) != nil -> {:error, :busy}
      true -> :ok
    end
  end

  defp authorize_registration(state, key, %{token: token}) do
    case state.flights[key] do
      %{token: ^token} -> :ok
      _ -> {:error, :activation_unconfirmed}
    end
  end

  defp activate_key(key, root, waiter, state) do
    pid = Actors.whereis(root.runtime, root.id)

    cond do
      closing_pid?(state, pid) ->
        {:reply, {:error, :hibernating}, state}

      actor = state.actors[pid] ->
        reply_activation(waiter, actor.config, root.config, {:ok, pid})
        {:noreply, state}

      Map.has_key?(state.restart_limits, key) ->
        {:reply, {:error, :restart_limit}, state}

      Map.has_key?(state.queued, key) or get_in(state, [:incarnations, key, :pid]) != nil ->
        {:reply, {:error, :busy}, state}

      Map.has_key?(state.owners, key) ->
        {:reply, {:error, :owned_by_parent}, state}

      map_size(state.flights) >= 32 ->
        {:reply, {:error, :busy}, state}

      true ->
        {:noreply, start_flight(state, key, root, [waiter])}
    end
  end

  defp start_flight(state, key, root, waiters) do
    token = make_ref()
    # Only the caller that started a flight may withdraw what it started.
    starter =
      case waiters do
        [{{pid, _}, _, _}] -> pid
        _ -> nil
      end

    task =
      Task.Supervisor.async_nolink(Actors.task_supervisor(root.runtime), fn ->
        Actors.start_activated(root, token)
      end)

    timer = Process.send_after(self(), {:activation_deadline, task.ref}, root.runtime.timeout)

    flight = %{
      waiters: waiters,
      task: task,
      timer: timer,
      token: token,
      root: root,
      pid: nil,
      starter: starter
    }

    state |> put_in([:flights, key], flight) |> put_in([:refs, task.ref], key)
  end

  defp restart(key, root, state) do
    now = System.monotonic_time(:millisecond)
    window = root.config.max_seconds * 1000
    recent = Enum.filter(root.restarts, &(now - &1 < window))

    if length(recent) >= root.config.max_restarts do
      limit = Lifecycle.start_timer(window, {:restart_limit, key})
      put_in(state.restart_limits[key], limit)
    else
      root = %{root | restarts: [now | recent], recovery: true}

      if map_size(state.flights) < 32 do
        start_flight(state, key, root, [])
      else
        put_in(state.queued[key], root)
      end
    end
  end

  defp settle(state, ref, result, retry? \\ true) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        state

      {key, refs} ->
        {flight, flights} = Map.pop(state.flights, key)
        Process.cancel_timer(flight.timer)
        result = if retry? and is_pid(flight.pid), do: {:ok, flight.pid}, else: result
        result = activation_result(state, result)
        config = flight.root.config

        actual =
          case result do
            {:ok, pid} -> state.actors[pid].config
            _ -> config
          end

        Enum.each(flight.waiters, &reply_activation(&1, actual, config, result))
        if match?({:ok, _}, result), do: send(elem(result, 1), {:activation_ready, flight.token})
        state = %{state | refs: refs, flights: flights}

        state =
          if retry? and flight.root.recovery and match?({:error, _}, result) and
               result != {:error, :conflict} and
               is_nil(flight.pid),
             do: restart(key, flight.root, state),
             else: state

        case Enum.take(state.queued, 1) do
          [{key, root}] when map_size(state.flights) < 32 ->
            start_flight(%{state | queued: Map.delete(state.queued, key)}, key, root, [])

          _ ->
            state
        end
    end
  end

  defp activation_result(state, {:ok, pid} = result) do
    cond do
      closing_pid?(state, pid) -> {:error, :hibernating}
      Process.alive?(pid) and is_map_key(state.actors, pid) -> result
      true -> {:error, :activation_unconfirmed}
    end
  end

  defp activation_result(_, result), do: result

  defp reply_activation({from, _, _}, actual, requested, {:ok, _}) when actual != requested,
    do: GenServer.reply(from, {:error, {:conflict, :lifecycle}})

  defp reply_activation({from, client, deadline}, _, _, {:ok, pid}) when is_pid(client),
    do: send(pid, {:activation_attach, from, client, deadline})

  defp reply_activation({from, _, _}, _, _, result), do: GenServer.reply(from, result)

  defp observe_actor(state, runtime, id) do
    key = key(runtime, id)
    pid = Actors.whereis(runtime, id)

    cond do
      closing_pid?(state, pid) ->
        {:uncertain, :closing}

      entry = state.actors[pid] ->
        # The live configuration lets a caller tell a matching key from a drifted one.
        info = %{callback: entry.callback, lifecycle: entry.config}

        case entry.parent do
          nil ->
            {:live, pid, :root, info}

          parent ->
            case state.actors[parent] do
              %{key: {_, parent_id}} -> {:live, pid, {parent_id, entry.tag}, info}
              nil -> {:uncertain, :parent_exiting}
            end
        end

      pid || state.flights[key] || state.queued[key] ->
        {:uncertain, :activating}

      true ->
        :absent
    end
  end

  defp same_owner?({:live, pid, owner, _}, {:live, pid, owner}), do: true
  defp same_owner?(_observed, _expected), do: false

  defp can_adopt(state, pid, owner) do
    case Map.fetch(state.actors, pid) do
      {:ok, %{key: key, parent: nil, restart_spec: restart_spec}} ->
        with :ok <- check_ancestors(state.actors, owner, pid), do: {:ok, key, restart_spec}

      {:ok, _} ->
        {:error, :already_has_parent}

      :error ->
        {:error, :not_found}
    end
  end

  defp drop_owner(state, key, owner) do
    if Map.get(state.owners, key) == owner do
      %{state | owners: Map.delete(state.owners, key)}
    else
      state
    end
  end

  defp check_ancestors(_state, nil, _pid), do: :ok
  defp check_ancestors(_state, pid, pid), do: {:error, :ownership_cycle}

  defp check_ancestors(actors, parent, pid),
    do: check_ancestors(actors, get_in(actors, [parent, :parent]), pid)
end
