defmodule ExAgent.Coordination.Actor do
  @moduledoc """
  Callback contract for actors supervised by `ExAgent.Coordination.Actors`. A handler returns
  the next state and an ordered list of directives. Unhandled signals can
  leave state unchanged and return an empty list.

  Child and source tags are scoped to their owner. A child can stop on parent
  exit, continue independently, or receive an orphan signal. Sources always
  stop when their owner exits. Timers belong to the owning process. Use the
  host's PostgreSQL and Oban integration when a timer must survive a restart.

  `init/1` runs while the runtime's supervisor starts the actor, and starts
  of the same runtime are serialized. Keep it pure and fast, like
  `validate/1`, and move slow setup to a signal handler or a `:job`.

  Handlers should return promptly. Use the `:job` directive for calls to a
  model or other slow work. Completion is bound to the admitted execution and
  sends `:job_finished` or `:job_failed` with `%{tag: tag, job: job}` to the
  same logical actor identity. After a crash the key must already be active
  when the watcher routes the terminal job. Otherwise `:job_stop` reports
  `:undelivered` and a later activation starts without that result.
  Stopping an actor explicitly retires its logical identity so a new actor
  reusing the key never inherits pending work. Each admitted delivery holds
  its own execution token. Orderly retirement cancels the actor's volatile
  jobs even with an explicit ID or external waiters. Interrupted effects
  and usage are unknown. Use host-started Jobs for shared work. A delivery holds
  its job slot until the receiving actor dequeues it or exits. Invalid job
  directives report `:directive_failed` with reason `:invalid_job`.

  `:start_source` calls the module's optional `validate/1` with the input
  before touching the live source under that tag. An error, or a start
  failure under a different ID, keeps the old source and reports
  `:directive_failed`. Under the same ID the old source must exit before
  its replacement starts, so only `validate/1` protects it. Relays from a
  source the owner stopped or replaced are discarded for the runtime
  timeout. The ingress outcome is `:source_retired`.

  `{:spawn_process, tag, spec}` starts a temporary OTP child in a private
  supervisor. The spec can also be a factory taking an `Actors.relay/2` handle.
  Replacing a process starts its successor before retiring it. Remove it with
  `{:stop_child, tag}`. The running owner receives `:process_exit` with
  `%{tag: tag, reason: reason}` on observed exit. Return another directive
  to restart it. Processes and handles are volatile. Re-arm on `:recovered`.

  `{:parent, signal}` is bound to the parent process the child was attached
  to. If that parent stopped and another actor now holds its key, the relay
  is rejected with the ingress outcome `:parent_retired` and the child
  receives `:directive_failed`.

  `{:publish, tag, bus, signal_or_signals}` publishes to a
  `ExAgent.Coordination.Bus` without blocking the handler. The publication
  runs in a task of the runtime with the runtime `:timeout` as its deadline.
  Its receipts return as the signal `:published` with
  `%{tag: tag, deliveries: deliveries}`; an unavailable bus or an invalid
  directive returns `:directive_failed` with target `{:publish, tag}`.
  Receipts are relayed through the actor's ingress and bound to this
  process, so a stopped or replaced actor never receives them. At most
  `:max_pending` publications run per actor (`:busy` beyond that) and an idle
  root waits for them. Calling `Bus.publish/3` inside a handler blocks the
  actor until each destination consumes the signal, so two actors publishing
  to each other that way time out; use the directive.

  A cron entry restored from a checkpoint, or re-armed after it fires, whose
  `:next_fire` fails stays in the calendar and in later checkpoints. The actor
  receives `:directive_failed` once and the runtime retries the entry with a
  backoff from 1 s up to 60 s. `{:cancel_timer, tag}` removes it.

  An actor can have 128 live timers. A malformed timer directive reports
  `:directive_failed` with reason `:invalid_timer`. An existing timer under
  the same tag stays armed. A checkpoint must contain at most 128 calendar
  entries with distinct tags.

      defmodule MyApp.CounterActor do
        @behaviour ExAgent.Coordination.Actor
        @impl true
        def init(n), do: %{count: n}
        @impl true
        def handle_signal(:inc, delta, data), do: {%{data | count: data.count + delta}, []}
        def handle_signal(_type, _payload, data), do: {data, []}
      end

  See [Keyed actors and teams](actors.md) and [Actor recipes](coordination-actors.md).

  **Stability — Candidate.**
  """
  @moduledoc stability: :candidate

  use GenServer, restart: :temporary

  alias ExAgent.Coordination.{Actors, Bus}

  alias ExAgent.Coordination.Actors.{
    Budget,
    CheckpointStore,
    Ingress,
    Lifecycle,
    LiveProcess,
    Ownership
  }

  alias ExAgent.{Jobs, Telemetry}

  @type tag :: term()
  @type signal :: {atom(), term()}
  @type parent_policy :: :stop | :continue | :emit_orphan
  @type restart_policy :: :transient | :temporary | :permanent
  @type directive ::
          {:spawn, tag(), term(), module(), term(), parent_policy(), restart_policy()}
          | {:spawn_process, tag(), process_spec() | (Actors.relay_handle() -> process_spec())}
          | {:adopt, tag(), term(), parent_policy()}
          | {:stop_child, tag()}
          | {:start_source, tag(), term(), module(), term()}
          | {:stop_source, tag()}
          | {:stop, term()}
          | {:send, term(), signal()}
          | {:parent, signal()}
          | {:schedule, tag(), non_neg_integer(), signal()}
          | {:repeat, tag(), pos_integer(), signal()}
          | {:cron, tag(), String.t(), String.t(), signal()}
          | {:cancel_timer, tag()}
          | {:job, tag(), String.t(), (-> term()), keyword()}
          | {:publish, tag(), atom() | pid(),
             ExAgent.Coordination.Signal.t() | [ExAgent.Coordination.Signal.t()]}

  @type process_spec :: Supervisor.child_spec() | {module(), term()} | module()

  @doc """
  Builds the initial state from the activation input. Keep it pure and fast:
  it runs inside the runtime's serialized start. A crash returns
  `{:error, {:start_failed, %{callback: module, error: error}}}` to the caller.
  """
  @callback init(term()) :: term()
  @callback handle_signal(atom(), term(), term()) :: {term(), [directive()]}

  @doc """
  Optional check of a source's input. An owner's `:start_source` calls it
  before it stops or replaces the live source under that tag. On
  `{:error, reason}` the old source keeps running and the owner receives
  `:directive_failed` with that reason. Another result or an exception
  reports `:invalid_source`. It runs in the owner, so keep it pure and fast.
  """
  @callback validate(term()) :: :ok | {:error, term()}

  @doc """
  Releases resources using the final actor data. The callback runs once in a
  monitored cleanup process within the child shutdown budget. Put handles
  needed by cleanup in the data. A stop directive supplies its own reason.
  Hibernate and idle supply `:normal` after saving. Orderly supervisor
  shutdown supplies the OTP reason after attempting the managed checkpoint.
  A direct `:kill` bypasses this callback.
  """
  @callback terminate(term(), term()) :: term()
  @optional_callbacks validate: 1, terminate: 2

  @cron_retry_ms 1_000
  @cron_retry_max_ms 60_000

  @doc false
  def start_link({runtime, id, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: Actors.name(runtime, id))

  @impl GenServer
  def init({runtime, id, callback, seed, parent, activation}) do
    config = if activation, do: activation.config, else: %Lifecycle{}
    Process.flag(:trap_exit, true)

    with {:ok, state, continuation} <-
           initialize(runtime, id, callback, seed, parent, activation, config),
         :ok <- Ingress.register(runtime, id, callback, parent),
         {:ok, incarnation} <- Ownership.register(runtime, id, callback, parent, activation) do
      {:ok, %{state | incarnation: incarnation}, continuation}
    else
      # Tagged so Actors can tell a decided refusal from a crash in init/1.
      {:stop, reason} -> {:stop, {__MODULE__, :refused, reason}}
      {:error, reason} -> {:stop, {__MODULE__, :refused, reason}}
    end
  end

  defp initialize(runtime, id, callback, seed, parent, activation, config) do
    state = %{
      runtime: runtime,
      id: id,
      incarnation: nil,
      store_fence:
        if(match?(%CheckpointStore{}, runtime.checkpoint_store),
          do: {:absent, :crypto.strong_rand_bytes(16)}
        ),
      callback: callback,
      data: nil,
      stop: nil,
      parent: monitor_parent(parent),
      lifecycle: config,
      activation: activation && activation.token,
      clients: %{},
      idle_timer: nil,
      retry_ms: 100,
      resources: %{},
      process_supervisor: nil,
      retired_sources: %{},
      publishing: %{},
      timers: %{}
    }

    if activation && activation.recovery && match?({:input, _}, seed) do
      {:input, input} = seed
      # Not :started again, but a fixed signal to re-arm volatile schedules.
      {:ok, %{state | data: init_data(callback, input)}, {:continue, {:recovered, :input}}}
    else
      initialize_state(seed, state)
    end
  end

  # gen_server takes a value thrown out of init as init's return value, so a
  # throw from the callback's init/1 becomes an ordinary start failure.
  defp init_data(callback, input) do
    callback.init(input)
  catch
    :throw, value -> :erlang.raise(:exit, {{:nocatch, value}, __STACKTRACE__}, __STACKTRACE__)
  end

  defp initialize_state({:input, input}, state),
    do: {:ok, %{state | data: init_data(state.callback, input)}, {:continue, :started}}

  defp initialize_state({:checkpoint, checkpoint}, state) do
    {previous, checkpoint} =
      if state.store_fence && is_map(checkpoint),
        do: Map.pop(checkpoint, :store_fence),
        else: {nil, checkpoint}

    with :ok <- Actors.validate_checkpoint(checkpoint),
         :ok <- Budget.check_state(state.runtime, checkpoint),
         {:ok, state} <- claim_checkpoint(state, previous) do
      restored =
        Enum.reduce(checkpoint.calendar, %{state | data: checkpoint.data}, &restore_cron/2)

      {:ok, restored, {:continue, {:recovered, :checkpoint}}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp claim_checkpoint(state, nil), do: {:ok, state}

  defp claim_checkpoint(%{store_fence: {:absent, token}} = state, {rev, old} = previous)
       when is_integer(rev) and rev > 0 and byte_size(old) == 16 do
    key = {state.runtime.partition, state.id}

    with :ok <- state.runtime.checkpoint_store.claim.(key, previous, token),
         do: {:ok, %{state | store_fence: {rev + 1, token}}}
  end

  defp claim_checkpoint(_, _), do: {:error, :invalid_checkpoint_fence}

  @impl GenServer
  def handle_continue(:started, state), do: next(apply_signal(state, :started, nil))

  def handle_continue({:recovered, from}, state),
    do: next(apply_signal(state, :recovered, %{from: from}))

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl GenServer
  def terminate(reason, state) do
    deadline = ExAgent.CallTimeout.deadline(Lifecycle.shutdown_timeout(state.runtime))

    state =
      if normal_exit?(reason) and reason not in [:normal, {:shutdown, :checkpoint_conflict}] and
           Lifecycle.managed?(state.lifecycle) and
           state.parent == nil and
           match?(%{save: _}, state.runtime.checkpoint_store) do
        # Effects cannot run during shutdown: keep only the handlers' data.
        {state, _} = drain_failures(state, :data)
        checkpoint(state, &save_to_store(state, &1), :shutdown)
        state
      else
        state
      end

    if normal_exit?(reason) do
      Ownership.retire(state.runtime, state.id, self())
    end

    if state.process_supervisor && Process.alive?(state.process_supervisor),
      do: Supervisor.stop(state.process_supervisor)

    if function_exported?(state.callback, :terminate, 2) do
      callback_reason =
        case state.stop do
          {:stop, requested} -> requested
          nil -> reason
        end

      Lifecycle.cleanup(state.callback, callback_reason, state.data, deadline, %{
        actor_id: state.id,
        partition: state.runtime.partition
      })
    end

    # Leave the inventory before exiting so `Actors.stop/2`, `{:stop, _}`,
    # idle and hibernate return with `count/1` and `list/2` already updated.
    # The Registry partition cleanup remains the fallback for `:kill`.
    Registry.unregister(state.runtime.registry, {:actor, state.runtime.partition, state.id})
    :ok
  end

  defp normal_exit?(:normal), do: true
  defp normal_exit?(:shutdown), do: true
  defp normal_exit?({:shutdown, _}), do: true
  defp normal_exit?(_), do: false

  @impl GenServer
  def handle_call(:snapshot, _from, state) do
    resources = Map.new(state.resources, fn {key, info} -> {key, Map.take(info, [:id, :pid])} end)
    parent = state.parent && Map.take(state.parent, [:id, :tag, :pid])

    snapshot = %{
      data: state.data,
      parent: parent,
      resources: resources,
      timers: Map.keys(state.timers)
    }

    {:reply, {:ok, snapshot}, state}
  end

  def handle_call({:hibernate, save, deadline}, {caller, _}, state) do
    if Ingress.valid?(caller, deadline) do
      {state, _} = drain_failures(state, :full)
      hibernate_now(state, save)
    else
      {:reply, {:error, :timeout}, state}
    end
  end

  def handle_call({:client_attach, client, deadline}, {caller, _}, state) do
    {result, state} = attach_client(state, client, caller, deadline)
    {:reply, result, state}
  end

  def handle_call({:client_detach, client, ref}, _from, state) do
    {:reply, :ok, remove_client(state, client, ref)}
  end

  def handle_call({:adopt_child, tag, id, pid, policy, deadline}, {caller, _}, state)
      when policy in [:stop, :continue, :emit_orphan] do
    with true <- Ingress.valid?(caller, deadline),
         ^pid <- Actors.whereis(state.runtime, id),
         :ok <- Budget.check_adoption(state.runtime, state.resources, tag),
         {:ok, state} <- adopt_child(state, tag, id, policy, pid) do
      {:reply, :ok, cancel_idle(state)}
    else
      false -> {:reply, {:error, :timeout}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :incarnation_changed}, state}
    end
  end

  def handle_call(
        {:actor_job, incarnation, _token, tag, %Jobs.Job{} = job},
        from,
        %{incarnation: incarnation} = state
      ) do
    type = if job.status == :succeeded, do: :job_finished, else: :job_failed
    # Ownership receives this before any reservation or close from this actor.
    GenServer.reply(from, job.status)
    next(apply_signal(state, type, %{tag: tag, job: job}))
  end

  def handle_call({:actor_job, _stale, _token, _tag, %Jobs.Job{}}, _from, state) do
    {:reply, :actor_stopped, state}
  end

  def handle_call(
        {:actor_job_lost, incarnation, _token, tag, _job_id, reason},
        from,
        %{incarnation: incarnation} = state
      ) do
    GenServer.reply(from, :unavailable)
    event(state, :directive_failed, %{kind: :job})
    next(apply_signal(state, :directive_failed, %{target: {:job, tag}, reason: reason}))
  end

  def handle_call({:actor_job_lost, _stale, _token, _tag, _job_id, _reason}, _from, state) do
    {:reply, :actor_stopped, state}
  end

  defp hibernate_now(%{stop: {:stop, _}} = state, _save) do
    {:stop, :normal, state} = next(state)
    {:stop, :normal, {:error, :actor_stopped}, state}
  end

  defp hibernate_now(state, :store), do: hibernate_now(state, &save_to_store(state, &1))

  defp hibernate_now(state, save) do
    cond do
      state.parent || attached_resources?(state) || map_size(state.clients) > 0 ->
        {:reply, {:error, :actor_is_attached}, state}

      true ->
        case checkpoint(state, save, :explicit) do
          :ok ->
            refuse_attaches()
            {:stop, :normal, :ok, state}

          {:blocked, reason} ->
            {:reply, {:error, reason}, state}

          {:error, :conflict} = conflict ->
            {:stop, {:shutdown, :checkpoint_conflict}, conflict, state}

          error ->
            {:reply, error, state}
        end
    end
  end

  defp idle_checkpoint(state) do
    case checkpoint(state, &save_to_store(state, &1), :idle) do
      :ok ->
        refuse_attaches()
        {:stop, :normal, state}

      {:blocked, _} ->
        {:noreply, state}

      {:error, :conflict} ->
        {:stop, {:shutdown, :checkpoint_conflict}, state}

      # Retrying the same state cannot fit; the next signal renews the deadline.
      {:error, {:capacity, :state_bytes, _}} ->
        {:noreply, state}

      {:error, _} ->
        {:noreply, arm_idle(%{state | retry_ms: min(state.retry_ms * 2, 5_000)}, state.retry_ms)}
    end
  end

  defp answer_activation_attach(state, {caller, _} = from, client, deadline) do
    {result, state} = attach_client(state, client, caller, deadline)

    reply =
      case result do
        {:ok, handle} -> {:ok, self(), handle}
        error -> error
      end

    GenServer.reply(from, reply)
    state
  end

  # Applies the signals this actor already queued for itself, in mailbox order,
  # so no promised :directive_failed is dropped by a save. Bounded: a handler
  # that keeps failing cannot hold the save forever.
  defp drain_failures(state, mode), do: drain_failures(state, mode, state.runtime.max_pending, 0)

  defp drain_failures(state, _mode, 0, applied), do: {state, applied}
  defp drain_failures(%{stop: {:stop, _}} = state, _mode, _left, applied), do: {state, applied}

  defp drain_failures(state, mode, left, applied) do
    receive do
      {:"$gen_cast", {:signal, type, payload}}
      when type in [:directive_failed, :resource_started, :process_exit] ->
        drain_failures(apply_drained(state, type, payload, mode), mode, left - 1, applied + 1)

      {:directive_rejected, target, reason} ->
        drain_failures(report_error(state, target, reason), mode, left - 1, applied)
    after
      0 -> {state, applied}
    end
  end

  defp apply_drained(state, type, payload, :full), do: apply_signal(state, type, payload)

  defp apply_drained(state, type, payload, :data) do
    {data, _directives} = state.callback.handle_signal(type, payload, state.data)
    %{state | data: data}
  end

  # Answers attachments that reached the mailbox before the idle deadline.
  defp serve_attaches(state) do
    receive do
      {:activation_attach, from, client, deadline} ->
        serve_attaches(answer_activation_attach(state, from, client, deadline))

      {:"$gen_call", {caller, _} = from, {:client_attach, client, deadline}} ->
        {result, state} = attach_client(state, client, caller, deadline)
        GenServer.reply(from, result)
        serve_attaches(state)
    after
      0 -> state
    end
  end

  # After a confirmed save admission is closed, so only earlier attaches remain.
  defp refuse_attaches do
    receive do
      {:activation_attach, from, _client, _deadline} ->
        GenServer.reply(from, {:error, :hibernating})
        refuse_attaches()

      {:"$gen_call", from, {:client_attach, _client, _deadline}} ->
        GenServer.reply(from, {:error, :hibernating})
        refuse_attaches()
    after
      0 -> :ok
    end
  end

  defp checkpoint(state, save, trigger) do
    calendar =
      for {tag, %{repeat: {:cron, expression, timezone}, signal: signal}} <- state.timers,
          do: {:cron, tag, expression, timezone, signal}

    checkpoint = %{version: 1, data: state.data, calendar: calendar}

    case close_within_budget(state, checkpoint, trigger) do
      :ok ->
        result = write_checkpoint(save, checkpoint)

        if result not in [:ok, {:error, :conflict}] and trigger != :shutdown,
          do: Ownership.open(state.runtime)

        event(state, :checkpoint, %{
          trigger: trigger,
          outcome: checkpoint_outcome(result)
        })

        result

      {:error, {:capacity, _, _}} = error ->
        error

      {:error, reason} ->
        {:blocked, reason}
    end
  end

  defp checkpoint_outcome(:ok), do: :saved
  defp checkpoint_outcome({:error, :conflict}), do: :conflict
  defp checkpoint_outcome(_), do: :failed

  # Over budget, nothing is written and signal admission never closes.
  defp close_within_budget(state, checkpoint, trigger) do
    case Budget.check_state(state.runtime, checkpoint) do
      :ok ->
        Ownership.close(state.runtime)

      error ->
        event(state, :checkpoint, %{trigger: trigger, outcome: :capacity})
        error
    end
  end

  defp write_checkpoint(save, checkpoint) do
    case save.(checkpoint) do
      :ok -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_checkpoint_result}
    end
  catch
    _, _ -> {:error, :checkpoint_failed}
  end

  defp save_to_store(
         %{
           store_fence: fence,
           runtime: %{checkpoint_store: %CheckpointStore{save: save}} = runtime,
           id: id
         },
         checkpoint
       ),
       do: save.({runtime.partition, id}, Map.put(checkpoint, :store_fence, fence))

  defp save_to_store(
         %{runtime: %{checkpoint_store: %{save: save}} = runtime, id: id},
         checkpoint
       ),
       do: save.({runtime.partition, id}, checkpoint)

  defp save_to_store(_, _), do: {:error, :checkpoint_store_unavailable}

  defp attach_client(state, client, caller, deadline) do
    cond do
      not Ingress.valid?(caller, deadline) ->
        {{:error, :timeout}, state}

      ref = state.clients[client] ->
        {{:ok, {state.id, self(), client, ref}}, state}

      map_size(state.clients) >= 1024 ->
        {{:error, :busy}, state}

      true ->
        ref = Process.monitor(client)
        state = put_in(state.clients[client], ref)
        {{:ok, {state.id, self(), client, ref}}, cancel_idle(state)}
    end
  end

  defp remove_client(state, client, ref) do
    if state.clients[client] == ref do
      Process.demonitor(ref, [:flush])
      renew_idle(%{state | clients: Map.delete(state.clients, client)})
    else
      state
    end
  end

  defp cancel_idle(%{idle_timer: nil} = state), do: state

  defp cancel_idle(state) do
    :erlang.cancel_timer(state.idle_timer)
    %{state | idle_timer: nil}
  end

  defp renew_idle(%{lifecycle: %{idle_timeout: :infinity}} = state), do: state

  defp renew_idle(state) do
    state = cancel_idle(%{state | retry_ms: 100})

    if state.activation == nil and state.parent == nil and map_size(state.clients) == 0 and
         not attached_resources?(state) and map_size(state.publishing) == 0 and
         Enum.all?(state.timers, fn {_, timer} -> match?({:cron, _, _}, timer.repeat) end) do
      arm_idle(state, state.lifecycle.idle_timeout)
    else
      state
    end
  end

  defp arm_idle(state, delay),
    do: %{state | idle_timer: Lifecycle.start_timer(delay, :actor_idle)}

  defp attached_resources?(state) do
    Enum.any?(state.resources, fn {_, info} -> not Map.has_key?(info, :generation) end)
  end

  @impl GenServer
  def handle_cast({:signal, type, payload}, state),
    do: next(apply_signal(state, type, payload))

  def handle_cast({:attach, parent}, state),
    do: {:noreply, cancel_idle(%{state | parent: monitor_parent(parent)})}

  @impl GenServer
  def handle_info({:activation_ready, token}, %{activation: token} = state),
    do: {:noreply, renew_idle(%{state | activation: nil})}

  def handle_info({:activation_attach, from, client, deadline}, state),
    do: {:noreply, answer_activation_attach(state, from, client, deadline)}

  def handle_info({:timeout, timer, :actor_idle}, %{idle_timer: timer} = state)
      when is_reference(timer) do
    state = serve_attaches(%{state | idle_timer: nil})
    {state, drained} = drain_failures(state, :full)

    # A served attach or a drained signal renews the deadline instead.
    if map_size(state.clients) > 0 or drained > 0 or state.idle_timer != nil do
      next(state)
    else
      idle_checkpoint(state)
    end
  end

  def handle_info(:actor_jobs_drained, %{idle_timer: nil} = state),
    do: {:noreply, renew_idle(state)}

  def handle_info({:timeout, ref, {:timer_retry, tag}}, state) do
    case state.timers do
      %{^tag => %{ref: ^ref, repeat: {:cron, expression, timezone} = repeat} = timer} ->
        case Actors.next_fire(state.runtime, expression, timezone) do
          {:ok, delay} ->
            {:noreply, put_timer(state, tag, delay, repeat, timer.signal)}

          {:error, _} ->
            retry = min(timer.retry_ms * 2, @cron_retry_max_ms)
            {:noreply, retain_cron(state, tag, repeat, timer.signal, retry)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:ingress, token, gate, caller, _deadline, :relay, _type, _payload},
        %{retired_sources: retired} = state
      )
      when is_map_key(retired, caller) do
    send(gate, {:ingress_done, token, {:error, :source_retired}})
    {:noreply, state}
  end

  def handle_info(
        {:ingress, token, gate, caller, deadline, {:process_relay, tag, gen}, type, payload},
        state
      ) do
    case state.resources[{:child, tag}] do
      %{generation: ^gen} ->
        handle_info({:ingress, token, gate, caller, deadline, :relay, type, payload}, state)

      _ ->
        send(gate, {:ingress_done, token, {:error, :source_retired}})
        {:noreply, state}
    end
  end

  def handle_info({:ingress, token, gate, caller, deadline, mode, type, payload}, state) do
    if Ingress.consumable?(mode, caller, deadline) do
      state = apply_signal(state, type, payload)
      reply = if mode == :call, do: {:ok, state.data}, else: :ok
      send(gate, {:ingress_done, token, reply})
      next(state)
    else
      send(gate, {:ingress_done, token, {:error, :timeout}})
      {:noreply, state}
    end
  end

  def handle_info({:directive_rejected, target, reason}, state),
    do: {:noreply, report_error(state, target, reason)}

  def handle_info({:DOWN, ref, :process, _, reason}, %{parent: %{ref: ref} = parent} = state) do
    :ok = Ownership.detach(state.runtime)
    state = %{state | parent: nil}

    case parent.policy do
      :stop ->
        {:stop, :normal, state}

      :continue ->
        {:noreply, renew_idle(state)}

      :emit_orphan ->
        next(apply_signal(state, :orphaned, %{parent: parent.id, reason: reason}))
    end
  end

  def handle_info({:DOWN, ref, :process, client, _}, %{clients: clients} = state)
      when :erlang.map_get(client, clients) == ref,
      do: {:noreply, remove_client(state, client, ref)}

  def handle_info({:DOWN, ref, :process, _, _}, %{publishing: publishing} = state)
      when is_map_key(publishing, ref) do
    state = %{state | publishing: Map.delete(publishing, ref)}
    {:noreply, if(state.idle_timer, do: state, else: renew_idle(state))}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Enum.find(state.resources, fn {_, info} -> info.ref == ref end) do
      {key, info} ->
        state = %{state | resources: Map.delete(state.resources, key)}
        next(renew_idle(resource_down(state, key, info, pid, reason)))

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, ref, {:timer, tag}}, state) do
    case state.timers do
      %{^tag => %{ref: ^ref, signal: {type, payload}, repeat: repeat}} ->
        state = %{state | timers: Map.delete(state.timers, tag)}
        state = renew_timer(state, tag, repeat, {type, payload})
        next(apply_signal(state, type, payload))

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _, reason}, state) when reason != :normal, do: {:stop, reason, state}
  def handle_info(_unexpected, state), do: {:noreply, state}

  defp apply_signal(state, type, payload) do
    {data, directives} = state.callback.handle_signal(type, payload, state.data)

    case Budget.check_batch(state.runtime, state.resources, directives) do
      :ok -> directives |> Enum.reduce(%{state | data: data}, &execute/2) |> renew_idle()
      {:error, reason} -> state |> report_error(:batch, reason) |> renew_idle()
    end
  end

  # Finish the whole accepted batch before closing ingress and retiring its jobs.
  defp next(%{stop: {:stop, reason}} = state) do
    Ownership.stop_target(state.runtime, state.id)
    event(state, :stop, %{reason_class: Lifecycle.reason_class(reason)})
    {:stop, :normal, state}
  end

  defp next(state), do: {:noreply, state}

  defp execute({:stop, reason}, state), do: %{state | stop: state.stop || {:stop, reason}}

  defp execute({:spawn_process, tag, spec}, state) do
    case state.resources[{:child, tag}] do
      %{generation: _} -> spawn_process(state, tag, spec)
      nil -> spawn_process(state, tag, spec)
      _ -> report_error(state, {:process, tag}, :tag_in_use)
    end
  end

  defp execute({:spawn, tag, id, callback, input, policy, restart}, state) do
    spec = %{
      id: id,
      callback: callback,
      input: input,
      policy: policy,
      restart: restart,
      restarts: []
    }

    start_resource(state, {:child, tag}, spec)
  end

  defp execute({:adopt, tag, id, policy}, state) do
    case adopt_child(state, tag, id, policy, Actors.whereis(state.runtime, id)) do
      {:ok, state} -> state
      {:error, reason} -> report_error(state, {:child, tag}, reason)
    end
  end

  defp execute({:stop_child, tag}, state), do: stop_resource(state, {:child, tag})

  defp execute({:start_source, tag, id, callback, input}, state) do
    key = {:source, tag}
    spec = %{id: id, callback: callback, input: input, policy: :stop}

    case validate_source(callback, input) do
      :ok -> replace_source(state, key, spec, state.resources[key])
      {:error, reason} -> report_error(state, key, reason)
    end
  end

  defp execute({:stop_source, tag}, state), do: stop_resource(state, {:source, tag})

  defp execute({:send, id, signal}, state), do: send_signal(state, id, signal, {:send, id})

  # Bound to the parent process this child was attached to, not to its key.
  defp execute({:parent, signal}, %{parent: %{id: id, pid: parent}} = state),
    do: send_signal(state, id, signal, :parent, {parent, :parent_retired})

  defp execute({:parent, _}, state), do: state

  defp execute({:schedule, tag, delay, {type, _} = signal}, state)
       when is_integer(delay) and delay >= 0 and is_atom(type),
       do: put_timer(state, tag, delay, nil, signal)

  defp execute({:repeat, tag, interval, {type, _} = signal}, state)
       when is_integer(interval) and interval > 0 and is_atom(type),
       do: put_timer(state, tag, interval, interval, signal)

  defp execute({kind, tag, _, _}, state) when kind in [:schedule, :repeat],
    do: report_error(state, {:timer, tag}, :invalid_timer)

  defp execute({:cron, tag, expression, timezone, {type, _} = signal}, state)
       when is_binary(expression) and is_binary(timezone) and is_atom(type) do
    case Actors.next_fire(state.runtime, expression, timezone) do
      {:ok, delay} -> put_timer(state, tag, delay, {:cron, expression, timezone}, signal)
      {:error, reason} -> report_error(state, {:timer, tag}, reason)
    end
  end

  defp execute({:cron, tag, _, _, _}, state),
    do: report_error(state, {:timer, tag}, :invalid_timer)

  defp execute({:cancel_timer, tag}, state), do: cancel_timer(state, tag)

  defp execute({:job, tag, name, fun, opts}, state), do: start_job(state, tag, name, fun, opts)

  defp execute({:publish, tag, bus, signals}, state) do
    signals = if is_list(signals), do: signals, else: [signals]

    cond do
      not ((is_atom(bus) and bus not in [nil, true, false]) or is_pid(bus)) or
          not Bus.valid_signals?(signals) ->
        report_error(state, {:publish, tag}, :invalid_publish)

      map_size(state.publishing) >= state.runtime.max_pending ->
        report_error(state, {:publish, tag}, :busy)

      true ->
        start_publish(state, tag, bus, signals)
    end
  end

  # The handler never waits for destinations to consume: the publication runs
  # in a runtime task and its receipts come back through this actor's ingress.
  defp start_publish(state, tag, bus, signals) do
    %{runtime: runtime, id: id} = state
    actor = self()

    case start_work_child(runtime, fn -> publish(runtime, id, actor, tag, bus, signals) end) do
      {:ok, task} ->
        put_in(state.publishing[Process.monitor(task)], tag)

      {:error, _} ->
        report_error(state, {:publish, tag}, :unavailable)
    end
  end

  defp publish(runtime, id, actor, tag, bus, signals) do
    {type, payload} =
      try do
        case Bus.publish(bus, signals, timeout: runtime.timeout) do
          {:ok, %{deliveries: deliveries}} ->
            {:published, %{tag: tag, deliveries: deliveries}}

          {:error, reason} ->
            {:directive_failed, %{target: {:publish, tag}, reason: reason}}
        end
      catch
        kind, _ ->
          {:directive_failed, %{target: {:publish, tag}, reason: {:publish_failed, kind}}}
      end

    if type == :directive_failed do
      Telemetry.execute([:actor, :directive_failed], %{count: 1}, %{
        actor_id: id,
        partition: runtime.partition,
        kind: :publish
      })
    end

    Ingress.defer(runtime, id, type, payload, {:publish, tag}, {actor, :not_found})
  end

  defp send_signal(state, id, {type, payload}, target, bound \\ nil) do
    case Ingress.defer(state.runtime, id, type, payload, target, bound) do
      :ok -> state
      {:error, reason} -> report_error(state, target, reason)
    end
  end

  defp start_job(%{runtime: %{jobs: nil}} = state, tag, _name, _fun, _opts),
    do: report_error(state, {:job, tag}, :jobs_unavailable)

  defp start_job(state, tag, name, fun, opts) do
    with {:ok, opts, job_id} <- job_options(name, fun, opts),
         jobs_pid when is_pid(jobs_pid) and jobs_pid != self() <-
           ExAgent.ServerCall.owner(state.runtime.jobs) do
      submit_watched_job(state, tag, name, fun, opts, job_id, jobs_pid)
    else
      {:error, reason} -> report_error(state, {:job, tag}, reason)
      _ -> report_error(state, {:job, tag}, :unavailable)
    end
  end

  defp job_options(name, fun, opts) when is_binary(name) and is_function(fun, 0) do
    opts = ExAgent.Options.validate!(opts, "actor job", [:id, :timeout, :notify])
    # Actor jobs use their execution watcher for notifications.
    {notify, opts} = Keyword.pop(opts, :notify)

    ExAgent.Options.check!(
      is_nil(notify) or is_function(notify, 1),
      "actor job",
      :notify,
      "arity 1"
    )

    opts =
      Keyword.put_new_lazy(opts, :id, fn ->
        "actor_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      end)

    {_, job_id, _} = Jobs.validate_watched!(name, fun, opts)
    {:ok, opts, job_id}
  rescue
    ArgumentError -> {:error, :invalid_job}
  end

  defp job_options(_, _, _), do: {:error, :invalid_job}

  defp submit_watched_job(state, tag, name, fun, opts, job_id, jobs_pid) do
    runtime = state.runtime
    id = state.id
    incarnation = state.incarnation
    token = make_ref()

    with {:ok, watcher} <- start_watcher(runtime, id, incarnation, tag, job_id, token, jobs_pid),
         :ok <-
           reserve_watched_job(runtime, id, incarnation, tag, token, job_id, watcher, jobs_pid) do
      send(watcher, {:watch_submitting, token})

      bind = &Ownership.bind_execution(runtime, id, incarnation, token, &1)

      case Jobs.start_watched(jobs_pid, name, fun, watcher, token, opts, runtime.timeout, bind) do
        {:ok, _job} ->
          send(watcher, {:watch_arm, token, :admitted})
          event(state, :job_start, %{job_id: job_id})
          state

        {:error, {:delivery_unconfirmed, ^job_id} = reason} ->
          send(watcher, {:watch_arm, token, :unconfirmed})
          report_error(state, {:job, tag}, reason)

        {:error, reason} ->
          send(watcher, {:watch_cancel, token})
          Ownership.release_job(runtime, id, incarnation, token)
          report_error(state, {:job, tag}, reason)
      end
    else
      {:error, reason} ->
        report_error(state, {:job, tag}, reason)
    end
  end

  defp reserve_watched_job(runtime, id, incarnation, tag, token, job_id, watcher, jobs_pid) do
    case Ownership.reserve_job(runtime, id, incarnation, tag, token, job_id, watcher, jobs_pid) do
      :ok ->
        :ok

      {:error, reason} ->
        send(watcher, {:watch_cancel, token})
        {:error, reason}
    end
  end

  defp start_watcher(runtime, id, incarnation, tag, job_id, token, jobs_pid) do
    actor = self()

    case start_work_child(runtime, fn ->
           watcher_init(actor, runtime, id, incarnation, tag, job_id, token, jobs_pid)
         end) do
      {:ok, watcher} ->
        mon = Process.monitor(watcher)

        result =
          receive do
            {:watcher_ready, ^token} ->
              {:ok, watcher}

            {:DOWN, ^mon, :process, ^watcher, reason} ->
              {:error, {:delivery_unconfirmed, reason}}
          after
            runtime.timeout ->
              # Admission hasn't started. A late or suspended watcher owns no work.
              Process.exit(watcher, :kill)
              {:error, {:delivery_unconfirmed, :timeout}}
          end

        Process.demonitor(mon, [:flush])
        result

      {:error, reason} ->
        {:error, {:delivery_unconfirmed, reason}}
    end
  end

  defp start_work_child(runtime, fun) do
    Task.Supervisor.start_child(Actors.task_supervisor(runtime), fun)
  catch
    :exit, reason -> {:error, reason}
  end

  defp watcher_init(actor, runtime, id, incarnation, tag, job_id, token, jobs_pid) do
    jobs_mon = Process.monitor(jobs_pid)
    actor_mon = Process.monitor(actor)
    send(actor, {:watcher_ready, token})

    receive do
      {:watch_submitting, ^token} ->
        Process.demonitor(actor_mon, [:flush])
        watch_loop(runtime, id, incarnation, tag, job_id, token, jobs_pid, jobs_mon, :submitting)

      {:watch_cancel, ^token} ->
        Process.demonitor(actor_mon, [:flush])
        Process.demonitor(jobs_mon, [:flush])
        :ok

      {:incarnation_retired, ^token} ->
        Process.demonitor(actor_mon, [:flush])
        Process.demonitor(jobs_mon, [:flush])
        :ok

      {:DOWN, ^actor_mon, :process, ^actor, _reason} ->
        Process.demonitor(jobs_mon, [:flush])
        Ownership.release_job(runtime, id, incarnation, token)
        :ok
    end
  end

  defp watch_loop(runtime, id, incarnation, tag, job_id, token, jobs_pid, jobs_mon, admission) do
    receive do
      {:watch_arm, ^token, mode} ->
        watch_loop(runtime, id, incarnation, tag, job_id, token, jobs_pid, jobs_mon, mode)

      {:watch_cancel, ^token} ->
        Process.demonitor(jobs_mon, [:flush])
        :ok

      {:incarnation_retired, ^token} ->
        Process.demonitor(jobs_mon, [:flush])
        emit_job_stop(runtime, id, job_id, :actor_stopped)
        :ok

      {:exagent_job_terminal, ^token, %Jobs.Job{} = job} ->
        Process.demonitor(jobs_mon, [:flush])
        deliver_job(runtime, id, incarnation, token, tag, job)

      {:exagent_job_rejected, ^token, reason} ->
        Process.demonitor(jobs_mon, [:flush])
        handle_job_rejected(runtime, id, incarnation, token, job_id, reason, admission)

      {:DOWN, ^jobs_mon, :process, ^jobs_pid, _reason} ->
        receive do
          {:exagent_job_terminal, ^token, %Jobs.Job{} = job} ->
            deliver_job(runtime, id, incarnation, token, tag, job)

          {:exagent_job_rejected, ^token, reason} ->
            handle_job_rejected(runtime, id, incarnation, token, job_id, reason, admission)
        after
          0 ->
            handle_jobs_down(runtime, id, incarnation, token, tag, job_id, admission)
        end
    end
  end

  defp handle_job_rejected(runtime, id, incarnation, token, job_id, reason, :submitting) do
    receive do
      {:watch_cancel, ^token} ->
        :ok

      {:watch_arm, ^token, :unconfirmed} ->
        Ownership.release_job(runtime, id, incarnation, token)
        emit_job_stop(runtime, id, job_id, reason)
        :ok

      {:incarnation_retired, ^token} ->
        :ok
    after
      runtime.timeout ->
        Ownership.release_job(runtime, id, incarnation, token)
        :ok
    end
  end

  defp handle_job_rejected(runtime, id, incarnation, token, job_id, reason, _other) do
    Ownership.release_job(runtime, id, incarnation, token)
    emit_job_stop(runtime, id, job_id, reason)
    :ok
  end

  defp handle_jobs_down(runtime, id, incarnation, token, tag, job_id, :submitting) do
    receive do
      {:watch_cancel, ^token} ->
        :ok

      {:watch_arm, ^token, :unconfirmed} ->
        Ownership.release_job(runtime, id, incarnation, token)
        emit_job_stop(runtime, id, job_id, :unavailable)
        :ok

      {:watch_arm, ^token, :admitted} ->
        deliver_job_lost(runtime, id, incarnation, token, tag, job_id)

      {:incarnation_retired, ^token} ->
        emit_job_stop(runtime, id, job_id, :actor_stopped)
        :ok
    after
      runtime.timeout ->
        Ownership.release_job(runtime, id, incarnation, token)
        emit_job_stop(runtime, id, job_id, :unavailable)
        :ok
    end
  end

  defp handle_jobs_down(runtime, id, incarnation, token, _tag, job_id, :unconfirmed) do
    Ownership.release_job(runtime, id, incarnation, token)
    emit_job_stop(runtime, id, job_id, :unavailable)
    :ok
  end

  defp handle_jobs_down(runtime, id, incarnation, token, tag, job_id, :admitted) do
    deliver_job_lost(runtime, id, incarnation, token, tag, job_id)
  end

  defp deliver_job(runtime, id, incarnation, token, tag, job) do
    request = {:actor_job, incarnation, token, tag, job}
    hand_off_job(runtime, id, incarnation, token, job.id, request)
  end

  defp deliver_job_lost(runtime, id, incarnation, token, tag, job_id) do
    request = {:actor_job_lost, incarnation, token, tag, job_id, {:result_unconfirmed, job_id}}
    hand_off_job(runtime, id, incarnation, token, job_id, request)
  end

  defp hand_off_job(runtime, id, incarnation, token, job_id, request) do
    case Ownership.deliver_job(runtime, id, incarnation, token, request) do
      :ok -> :ok
      {:error, reason} -> emit_job_stop(runtime, id, job_id, reason)
    end
  end

  defp emit_job_stop(runtime, id, job_id, outcome),
    do: Ownership.emit_job_stop(runtime.partition, id, job_id, outcome)

  defp adopt_child(state, tag, id, policy, pid) do
    key = {:child, tag}

    with false <- Map.has_key?(state.resources, key),
         current when is_pid(current) and current != self() <- pid,
         {:ok, restart_spec} <-
           Ownership.adopt(state.runtime, current, parent(state, tag, policy)) do
      spec = Map.merge(restart_spec, %{id: id, policy: policy})
      {:ok, record_resource(state, key, spec, current)}
    else
      reason -> {:error, resource_error(reason)}
    end
  end

  defp spawn_process(state, tag, spec) do
    runtime = state.runtime
    gen = make_ref()
    handle = Actors.process_handle(runtime, state.id, tag, gen)
    {:ok, supervisor} = LiveProcess.supervisor(state.process_supervisor, runtime)
    state = %{state | process_supervisor: supervisor}

    case LiveProcess.start(supervisor, gen, spec, handle, Lifecycle.shutdown_timeout(runtime)) do
      {:ok, pid, ref} ->
        key = {:child, tag}
        info = %{pid: pid, ref: ref, generation: gen}
        state = stop_resource(state, key)

        GenServer.cast(
          self(),
          {:signal, :resource_started, %{kind: :process, tag: tag, pid: pid}}
        )

        put_in(state.resources[key], info)

      {:error, reason} ->
        report_error(state, {:process, tag}, reason)
    end
  end

  defp start_resource(state, {_, tag} = key, spec) do
    with false <- Map.has_key?(state.resources, key),
         {:ok, pid} <-
           Actors.start_actor(
             state.runtime,
             spec.id,
             spec.callback,
             spec.input,
             parent_with_restart_spec(state, tag, spec)
           ) do
      record_resource(state, key, spec, pid)
    else
      {:error, _} = reason ->
        state |> release_resource(spec) |> report_error(key, resource_error(reason))

      reason ->
        report_error(state, key, resource_error(reason))
    end
  end

  defp parent(state, tag, policy), do: %{pid: self(), id: state.id, tag: tag, policy: policy}

  defp parent_with_restart_spec(state, tag, spec) do
    parent = parent(state, tag, spec.policy)
    Map.put(parent, :restart_spec, Map.take(spec, [:callback, :input, :restart, :restarts]))
  end

  defp monitor_parent(nil), do: nil

  defp monitor_parent(parent) do
    parent |> Map.delete(:restart_spec) |> Map.put(:ref, Process.monitor(parent.pid))
  end

  defp record_resource(state, {kind, tag} = key, spec, pid) do
    info = Map.merge(spec, %{pid: pid, ref: Process.monitor(pid)})

    GenServer.cast(
      self(),
      {:signal, :resource_started, %{kind: kind, tag: tag, id: spec.id, pid: pid}}
    )

    %{state | resources: Map.put(state.resources, key, info)}
  end

  defp validate_source(callback, input) when is_atom(callback) do
    if Code.ensure_loaded?(callback) and function_exported?(callback, :validate, 1) do
      case callback.validate(input) do
        :ok -> :ok
        {:error, _} = error -> error
        _ -> {:error, :invalid_source}
      end
    else
      :ok
    end
  catch
    _, _ -> {:error, :invalid_source}
  end

  defp validate_source(_callback, _input), do: :ok

  defp replace_source(state, key, spec, nil), do: start_resource(state, key, spec)

  # One registered name per ID: the old source exits before its replacement starts.
  defp replace_source(state, key, %{id: id} = spec, %{id: id}),
    do: state |> stop_resource(key) |> start_resource(key, spec)

  defp replace_source(state, key, spec, old) do
    state = start_resource(%{state | resources: Map.delete(state.resources, key)}, key, spec)

    if Map.has_key?(state.resources, key),
      do: terminate_resource(state, key, old),
      else: put_in(state.resources[key], old)
  end

  defp stop_resource(state, key) do
    case Map.pop(state.resources, key) do
      {nil, _} -> state
      {info, resources} -> terminate_resource(%{state | resources: resources}, key, info)
    end
  end

  defp terminate_resource(state, {_, tag}, %{generation: generation, pid: pid, ref: ref}) do
    Supervisor.terminate_child(state.process_supervisor, generation)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> process_exit(state, tag, reason)
    end
  end

  defp terminate_resource(state, {kind, _}, info) do
    Process.demonitor(info.ref, [:flush])
    DynamicSupervisor.terminate_child(state.runtime.supervisor, info.pid)
    state = if kind == :source, do: retire_source(state, info.pid), else: state
    release_resource(state, info)
  end

  # Relays admitted before the source exited expire within the runtime timeout.
  defp retire_source(state, pid) do
    now = System.monotonic_time(:millisecond)

    live =
      for {source, until} <- state.retired_sources, until > now, into: %{}, do: {source, until}

    %{state | retired_sources: Map.put(live, pid, now + state.runtime.timeout)}
  end

  defp process_exit(state, tag, reason) do
    event(state, :process_exit, %{reason_class: Lifecycle.reason_class(reason)})
    GenServer.cast(self(), {:signal, :process_exit, %{tag: tag, reason: reason}})
    state
  end

  defp resource_down(state, {_, tag}, %{generation: _}, _pid, reason),
    do: process_exit(state, tag, reason)

  defp resource_down(state, {kind, tag} = key, info, pid, reason) do
    payload = %{kind: kind, tag: tag, id: info.id, pid: pid, reason: reason}
    state = apply_signal(state, :resource_exited, payload)

    case info do
      %{callback: _} when kind == :child and is_nil(state.stop) ->
        restart_child(state, key, info, reason)

      _ ->
        release_resource(state, info)
    end
  end

  defp restart_child(state, _key, %{restart: :temporary} = info, _reason),
    do: release_resource(state, info)

  defp restart_child(state, _key, %{restart: :transient} = info, reason)
       when reason in [:normal, :shutdown],
       do: release_resource(state, info)

  defp restart_child(state, _key, %{restart: :transient} = info, {:shutdown, _}),
    do: release_resource(state, info)

  defp restart_child(state, key, info, _reason) do
    now = System.monotonic_time(:millisecond)
    {max_restarts, period} = state.runtime.restart_intensity
    restarts = Enum.filter(info.restarts, &(now - &1 < period))

    cond do
      Map.has_key?(state.resources, key) ->
        release_resource(state, info)

      length(restarts) >= max_restarts ->
        state |> release_resource(info) |> report_error(key, :restart_limit)

      true ->
        start_resource(state, key, %{info | restarts: [now | restarts]})
    end
  end

  defp release_resource(state, info) do
    unless Enum.any?(state.resources, fn {_, resource} ->
             match?(%{id: id} when id == info.id, resource)
           end) do
      :ok = Ownership.release(state.runtime, info.id)
    end

    state
  end

  defp report_error(state, key, reason) do
    event(state, :directive_failed, %{kind: directive_kind(key)})
    GenServer.cast(self(), {:signal, :directive_failed, %{target: key, reason: reason}})
    state
  end

  defp directive_kind({kind, _}), do: kind
  defp directive_kind(kind), do: kind

  defp event(state, event, meta) do
    meta = Map.merge(meta, %{actor_id: state.id, partition: state.runtime.partition})
    Telemetry.execute([:actor, event], %{count: 1}, meta)
  end

  defp resource_error(true), do: :tag_in_use
  defp resource_error(nil), do: :not_found
  defp resource_error({:error, reason}), do: reason
  defp resource_error(pid) when is_pid(pid), do: :cannot_adopt_self

  defp renew_timer(state, _tag, nil, _signal), do: state

  defp renew_timer(state, tag, {:cron, _, _} = repeat, signal),
    do: arm_cron(state, tag, repeat, signal)

  defp renew_timer(state, tag, repeat, signal), do: put_timer(state, tag, repeat, repeat, signal)

  defp restore_cron({:cron, tag, expression, timezone, signal}, state),
    do: arm_cron(state, tag, {:cron, expression, timezone}, signal)

  # An existing schedule whose next fire cannot be computed stays in the
  # calendar, and so in checkpoints, and is retried with a bounded backoff.
  defp arm_cron(state, tag, {:cron, expression, timezone} = repeat, signal) do
    case Actors.next_fire(state.runtime, expression, timezone) do
      {:ok, delay} ->
        put_timer(state, tag, delay, repeat, signal)

      {:error, reason} ->
        state
        |> report_error({:timer, tag}, reason)
        |> retain_cron(tag, repeat, signal, @cron_retry_ms)
    end
  end

  defp retain_cron(state, tag, repeat, signal, retry_ms) do
    if Lifecycle.timer_slot?(state.timers, tag) do
      state = cancel_timer(state, tag)
      ref = Lifecycle.start_timer(retry_ms, {:timer_retry, tag})
      timer = %{ref: ref, repeat: repeat, signal: signal, retry_ms: retry_ms}
      put_in(state.timers[tag], timer)
    else
      report_error(state, {:timer, tag}, :timer_capacity)
    end
  end

  defp put_timer(state, tag, delay, repeat, signal) do
    if Lifecycle.timer_slot?(state.timers, tag) do
      state = cancel_timer(state, tag)
      ref = Lifecycle.start_timer(delay, {:timer, tag})

      put_in(state.timers[tag], %{ref: ref, repeat: repeat, signal: signal})
    else
      report_error(state, {:timer, tag}, :timer_capacity)
    end
  end

  defp cancel_timer(state, tag) do
    {timer, timers} = Map.pop(state.timers, tag)
    if timer, do: Process.cancel_timer(timer.ref)
    %{state | timers: timers}
  end
end
