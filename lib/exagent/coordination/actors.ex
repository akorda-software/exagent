defmodule ExAgent.Coordination.Actors do
  @moduledoc """
  An opt-in local supervisor for actors addressed by application keys.

  Add `{ExAgent.Coordination.Actors, runtime}` to your supervision tree. Each
  runtime has its own Registry and DynamicSupervisor names. Each actor has a
  bounded signal ingress. `:jobs` names an optional `ExAgent.Jobs` server for
  background work. Signals are volatile. Use `ExAgent.Jobs.Durable` when work
  must survive a node loss.

  `:max_pending` is the maximum number of admitted signal attempts per actor
  (default `32`). `:timeout` is the deadline in milliseconds for a signal
  (covering admission and wait) or a cold activation (default `5000`). A signal
  still queued at its deadline is discarded without releasing its ingress slot
  early. `:delivery_unconfirmed` means the handler might already be running.
  An admitted relay survives its sender. A relay that expires in the mailbox
  reports `:timeout` to a live sender via `:directive_failed`. A target that
  exits before acknowledging a relay reports `:delivery_unconfirmed`.
  `:restart_intensity` is a `{count, period_ms}` pair, default `{3, 5000}`.

  `:checkpoint_store` provides `load` and `save` functions keyed by
  `{partition, id}`. A checkpoint is `%{version: 1, data: state, calendar: entries}`.
  `ExAgent.Coordination.Actors.CheckpointStore.store/2` builds these functions
  for ETS and PostgreSQL. Hosts can also supply their own functions.
  `:next_fire` takes a calendar expression
  and time zone and returns `{:ok, positive_delay_ms}` or `{:error, reason}`.
  Supply a scheduler in the host when using calendar directives, for example
  `ExAgent.Coordination.Actors.Calendar.scheduler(fold: :first)` with the
  optional `crontab` dependency. `ExAgent.Coordination.Actors.Topology`
  reconciles teams of actors under this runtime.

  The configuration validated when the runtime starts is authoritative. Calls
  use only the addresses of the struct they receive (`:registry` and
  `:partition`), so `%Actors{registry: ..., supervisor: ...}` rebuilt from the
  registered names reaches the running runtime with its store, scheduler,
  limits and budgets. Calling a runtime that is not running raises
  `ArgumentError`.

  An actor's `init/1` runs while the runtime's `DynamicSupervisor` starts it,
  which serializes the starts of the whole runtime. Keep `init/1` pure and
  fast, like `validate/1`: a slow initializer delays every other start, and an
  activation waiting past `:timeout` returns `{:error, :activation_unconfirmed}`.
  Move slow setup to a signal handler or a `:job` directive.

  A start that crashes in `init/1` returns
  `{:error, {:start_failed, %{callback: module, error: error}}}`. `error` is
  the exception module, `:throw` or `:exit`. The reason never carries the
  stacktrace or the input, so receipts and `:directive_failed` payloads are
  safe to hand to other components. OTP still logs its own crash report.

  Optional budgets, each `:infinity` (the default) or a non-negative integer,
  apply to every actor of the runtime:

    * `:max_directives_per_signal` and `:max_resources` are checked before a
      transition's directives run. `:max_resources` counts tracked children
      (including live processes) and sources after each directive of the batch, assuming every start
      succeeds. An excess applies no directive of the batch, keeps the data
      from before the transition and sends the actor `:directive_failed` with
      `%{target: :batch, reason: {:capacity, :directives | :resources, count}}`.
      The triggering signal is consumed, not redelivered.
    * `:max_state_bytes` bounds `:erlang.external_size/1` of the checkpoint map
      handed to the writer or returned by the loader. It is not checked on each
      transition and is not a memory limit. An oversized save writes nothing and
      returns `{:error, {:capacity, :state_bytes, bytes}}` while the actor keeps
      running. An idle root then stays awake until a later signal renews its
      deadline. Restoring an oversized checkpoint fails with the same reason
      before any calendar entry is armed, and leaves no live actor or claim.

      runtime = %ExAgent.Coordination.Actors{registry: MyApp.ActorReg, supervisor: MyApp.Actors}
      {:ok, _pid} = ExAgent.Coordination.Actors.get_or_start(runtime, "order-17", OrderActor, seed)

  See [Keyed actors and teams](actors.md) and [Actor recipes](coordination-actors.md).

  **Stability — Candidate.**
  """
  @moduledoc stability: :candidate

  use Supervisor

  alias ExAgent.Coordination.Actor
  alias ExAgent.Coordination.Actors.{Budget, Ingress, Inventory, Lifecycle, Ownership}

  @enforce_keys [:registry, :supervisor]
  defstruct [
    :registry,
    :supervisor,
    :partition,
    :checkpoint_store,
    :next_fire,
    :jobs,
    max_pending: 32,
    timeout: 5_000,
    restart_intensity: {3, 5_000},
    max_directives_per_signal: :infinity,
    max_resources: :infinity,
    max_state_bytes: :infinity
  ]

  def child_spec(%__MODULE__{supervisor: id} = runtime) do
    %{id: id, start: {__MODULE__, :start_link, [runtime]}, type: :supervisor}
  end

  def start_link(%__MODULE__{} = runtime), do: Supervisor.start_link(__MODULE__, runtime)

  @impl Supervisor
  def init(runtime) do
    {restarts, window} = runtime.restart_intensity

    unless is_integer(runtime.max_pending) and runtime.max_pending > 0 and
             is_integer(runtime.timeout) and runtime.timeout > 0 and
             is_integer(restarts) and restarts >= 0 and is_integer(window) and window > 0 do
      raise ArgumentError, "actor limits and timeout must be positive integers"
    end

    Budget.validate!(runtime)

    Supervisor.init(
      [
        # Calls resolve their configuration here, not from the caller's struct.
        {Registry, keys: :unique, name: runtime.registry, meta: [runtime: runtime]},
        {Task.Supervisor, name: task_supervisor(runtime)},
        Supervisor.child_spec(
          {DynamicSupervisor, strategy: :one_for_one, name: process_supervisors(runtime)},
          id: :process_supervisors
        ),
        {Ownership, runtime},
        {ExAgent.Coordination.Actors.Topology.Store, runtime},
        {DynamicSupervisor, strategy: :one_for_one, name: runtime.supervisor}
      ],
      strategy: :rest_for_one
    )
  end

  @doc "Address actors in a logical partition of the same running supervisor."
  def partition(%__MODULE__{} = runtime, key), do: %{runtime | partition: key}

  @doc false
  # The running supervisor's validated configuration is authoritative. Only the
  # caller's addresses (registry and partition) are kept.
  def resolve(%__MODULE__{registry: registry, partition: partition}) do
    case Registry.meta(registry, :runtime) do
      {:ok, %__MODULE__{} = runtime} -> %{runtime | partition: partition}
      :error -> raise ArgumentError, "#{inspect(registry)} is not an actor runtime registry"
    end
  end

  @doc "Start an actor under this runtime with an application-supplied ID."
  def start(%__MODULE__{} = runtime, id, callback, input) do
    start_actor(resolve(runtime), id, callback, input, nil)
  end

  @doc "Get the live actor, restore its saved state, or start it with the supplied input."
  def get_or_start(%__MODULE__{} = runtime, id, callback, input) do
    Ownership.activate(resolve(runtime), id, callback, input)
  end

  @doc """
  Activate a key with a lifecycle policy. The defaults are `:restart`
  `:temporary` and `:idle_timeout` `:infinity`. A `:transient` root recovers
  from storage or its original input after an abnormal exit. Recovery from
  input calls `init/1` and then delivers the fixed signal `:recovered` with
  `%{from: :input}` instead of `:started`, so a root that arms calendar
  entries on `:started` can arm them again idempotently. Recovery from a
  checkpoint restores the data and calendar, then delivers `:recovered` with
  `%{from: :checkpoint}`. This also applies to thaw and activation after idle. The default
  budget is three restarts in five seconds (`:max_restarts`, `:max_seconds`).
  Exhaustion returns `{:error, :restart_limit}` for one window or until stop.

  A finite idle timeout (milliseconds) checkpoints an unattached, eligible
  root. A writer conflict stops the actor with `{:shutdown, :checkpoint_conflict}`.
  Other failed writes keep its state alive and retry with backoff. It
  requires the runtime's `:checkpoint_store`; without one the call raises
  `ArgumentError`. Orderly runtime shutdown also
  attempts a checkpoint for managed roots without outstanding jobs, within
  the smaller of the runtime timeout and the OTP child shutdown limit (5 s).

  With `attach: client_pid`, success is `{:ok, actor_pid, attachment}` after
  the actor monitors the client. A different lifecycle on a live or starting
  key returns `{:error, {:conflict, :lifecycle}}`.
  """
  def get_or_start(%__MODULE__{} = runtime, id, callback, input, opts) do
    {config, client} = Lifecycle.parse!(opts)
    runtime = resolve(runtime)
    Lifecycle.require_store!(config, runtime)
    Ownership.activate(runtime, id, callback, input, config, client)
  end

  @doc "Keep the current incarnation awake. Reattaching the same PID returns its existing handle."
  def attach(runtime, id, client) when is_pid(client) do
    runtime = resolve(runtime)

    case whereis(runtime, id) do
      nil ->
        {:error, :not_found}

      pid ->
        if Ownership.closing?(runtime, pid),
          do: {:error, :hibernating},
          else:
            request_pid(
              pid,
              {:client_attach, client, ExAgent.CallTimeout.deadline(runtime.timeout)},
              runtime.timeout
            )
    end
  end

  def attach(_runtime, _id, _client), do: raise(ArgumentError, "actor attachment requires a PID")

  @doc "Release an attachment. Releasing it again or after the actor exits succeeds."
  def detach(runtime, {id, actor, client, ref})
      when is_pid(actor) and is_pid(client) and is_reference(ref) do
    runtime = resolve(runtime)

    if whereis(runtime, id) == actor do
      case request_pid(actor, {:client_detach, client, ref}, runtime.timeout) do
        {:error, :delivery_unconfirmed} = error -> if Process.alive?(actor), do: error, else: :ok
        result -> result
      end
    else
      :ok
    end
  end

  def detach(_runtime, _attachment), do: raise(ArgumentError, "invalid actor attachment")

  @doc "Deliver a signal and return the receiving actor's state."
  def call(runtime, id, type, payload),
    do: Ingress.deliver(resolve(runtime), id, type, payload, :call)

  @doc "Admit a volatile signal. Returns `{:error, :busy}` at the ingress limit."
  def dispatch(runtime, id, type, payload),
    do: Ingress.deliver(resolve(runtime), id, type, payload, :dispatch)

  @opaque relay_handle ::
            {:actor_relay, {pid(), pid()}, term(), term(), pos_integer(), term(), reference()}

  @doc false
  @spec process_handle(struct(), term(), term(), reference()) :: relay_handle()
  def process_handle(runtime, id, tag, generation) do
    [{owner, %{pid: gate}}] = Registry.lookup(runtime.registry, {:actor, runtime.partition, id})
    {:actor_relay, {owner, gate}, runtime.partition, id, runtime.timeout, tag, generation}
  end

  @doc """
  Delivers a signal through the bounded ingress of the process's original owner.
  A `:spawn_process` factory receives the opaque handle. Use it after child
  initialization. A replaced process or owner returns `{:error, :source_retired}`.
  The handle is local to the VM and its generation.
  """
  @spec relay(relay_handle(), Actor.signal()) :: :ok | {:error, term()}
  def relay({:actor_relay, endpoint, partition, id, timeout, tag, generation}, {type, payload})
      when is_atom(type) do
    Ingress.relay(
      endpoint,
      partition,
      id,
      timeout,
      {:process_relay, tag, generation},
      type,
      payload
    )
  end

  @doc false
  # A dispatch bounded by the caller's remaining budget and the runtime timeout.
  def dispatch_within(runtime, id, type, payload, timeout) do
    runtime = resolve(runtime)

    Ingress.deliver(
      %{runtime | timeout: min(runtime.timeout, timeout)},
      id,
      type,
      payload,
      :dispatch
    )
  end

  @doc "Read state and the live actor's tracked resources."
  def snapshot(runtime, id), do: request(resolve(runtime), id, :snapshot)

  @doc """
  Lists registered actors in this partition, in registration order. Returns
  `%{items: [{id, pid, callback}], cursor: next}`. Pass `after: next` to
  continue until the cursor is `nil`. The page `:limit` defaults to 100 and
  accepts 1 through 1,000. Pages reflect live registrations as they are read.
  """
  def list(runtime, opts \\ []), do: Inventory.page(resolve(runtime), opts)

  @doc "Counts actor registrations in the addressed partition of this runtime."
  def count(runtime), do: Inventory.count(resolve(runtime))

  @doc """
  Save a standalone actor's state and calendar schedules through a host writer.
  The actor stops after a confirmed save. A writer returning `{:error, :conflict}`
  fences this incarnation and stops it. Other failures keep it running.
  A queued request is discarded if its deadline passes or its caller exits
  before the actor starts it. A writer already running may still finish.
  Unconsumed job deliveries return `{:error, :jobs_pending}` before the write.
  During a successful save, activation and signal admission return
  `{:error, :hibernating}` for the closing PID until it exits.
  A checkpoint excludes one-shot timers, interval timers, and live children.
  Before it saves, the actor handles the `:directive_failed` signals it has
  already queued for itself.
  """
  def hibernate(runtime, id, save) when is_function(save, 1),
    do: request(resolve(runtime), id, {:hibernate, save})

  @doc "Hibernate using the runtime's checkpoint store, scoped by partition and ID."
  def hibernate(%__MODULE__{} = runtime, id) do
    case resolve(runtime) do
      %{checkpoint_store: %{save: _}} = runtime ->
        request(runtime, id, {:hibernate, :store})

      _ ->
        {:error, :checkpoint_store_unavailable}
    end
  end

  @doc "Restore a standalone actor from a checkpoint returned by the host store."
  def thaw(runtime, id, callback, checkpoint),
    do: start_child(resolve(runtime), id, callback, {:checkpoint, checkpoint}, nil)

  def whereis(runtime, id) do
    case GenServer.whereis(name(runtime, id)) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      nil -> nil
    end
  end

  @doc """
  Stop an actor and retire its logical identity. A later start can reuse its
  ID and never inherits pending work. When a crashed actor left only pending
  job deliveries under the key, `stop/2` retires them and returns `:ok`: their
  executions are cancelled and `:job_stop` reports `:actor_stopped`. A waiting
  reader sees `:cancelled` with an `actor_stopped` diagnostic for interrupted work. Returns
  `{:error, :not_found}` when the key has no actor, activation or pending work.
  """
  def stop(runtime, id) do
    case Ownership.stop_target(runtime, id) do
      {:ok, pid} -> GenServer.stop(pid, :normal)
      result -> result
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
    :exit, {:normal, _} -> :ok
  end

  @doc false
  def start_actor(runtime, id, callback, input, %{pid: owner} = parent) do
    with :ok <- Ownership.reserve(runtime, id, owner) do
      seed = {:input, input}

      case start_child(runtime, id, callback, seed, parent) do
        {:error, {:already_started, pid}} = conflict ->
          if retiring_resource?(runtime, id, pid, parent.id) and await_exit(pid, runtime.timeout),
            do: start_child(runtime, id, callback, seed, parent),
            else: conflict

        result ->
          result
      end
    end
  end

  def start_actor(runtime, id, callback, input, parent) do
    start_child(runtime, id, callback, {:input, input}, parent)
  end

  # A resource bound to stop with the previous owner can still be cleaning
  # up when the recovered owner requests its ID. Never displace a live owner.
  defp retiring_resource?(runtime, id, pid, owner_id) do
    case Registry.lookup(runtime.registry, {:actor, runtime.partition, id}) do
      [{^pid, %{stop_parent: {^owner_id, previous}}}] -> not Process.alive?(previous)
      [] -> true
      _ -> false
    end
  end

  defp await_exit(pid, timeout) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  defp start_child(runtime, id, callback, seed, parent, activation \\ nil) do
    spec = {Actor, {runtime, id, callback, seed, parent, activation}}

    spec =
      if activation && Lifecycle.managed?(activation.config),
        do: Supervisor.child_spec(spec, shutdown: Lifecycle.shutdown_timeout(runtime)),
        else: spec

    runtime.supervisor |> start_registered(spec, 10) |> start_result(callback)
  end

  # Actor.init tags the refusals it decides; anything else is a crash.
  defp start_result({:error, {Actor, :refused, reason}}, _callback), do: {:error, reason}
  defp start_result({:error, {:already_started, _}} = result, _callback), do: result
  defp start_result({:error, reason}, callback), do: {:error, start_failure(callback, reason)}
  defp start_result(result, _callback), do: result

  @doc false
  # The only shape of a crashed start: no stacktrace, arguments or input.
  def start_failure(callback, reason) do
    error =
      case reason do
        {{:nocatch, _}, stack} when is_list(stack) ->
          :throw

        {exception, stack} when is_exception(exception) and is_list(stack) ->
          exception.__struct__

        {reason, [{_, _, _, _} | _] = stack} ->
          Exception.normalize(:error, reason, stack).__struct__

        _ ->
          :exit
      end

    {:start_failed, %{callback: callback, error: error}}
  end

  # Registry and the actor's parent receive separate DOWN messages.
  defp start_registered(supervisor, spec, attempts) do
    case DynamicSupervisor.start_child(supervisor, spec) do
      {:error, {:already_started, pid}} = error when attempts > 0 ->
        if Process.alive?(pid) do
          error
        else
          Process.sleep(5)
          start_registered(supervisor, spec, attempts - 1)
        end

      result ->
        result
    end
  end

  @doc false
  def name(runtime, id), do: {:via, Registry, {runtime.registry, {:actor, runtime.partition, id}}}

  @doc false
  def task_supervisor(runtime), do: {:via, Registry, {runtime.registry, :work}}

  @doc false
  def process_supervisors(runtime), do: {:via, Registry, {runtime.registry, :process_supervisors}}

  @doc false
  def next_fire(%{next_fire: nil}, _expression, _timezone), do: {:error, :calendar_unconfigured}

  def next_fire(%{next_fire: next_fire}, expression, timezone) do
    case next_fire.(expression, timezone) do
      {:ok, delay} when is_integer(delay) and delay > 0 -> {:ok, delay}
      {:error, _} = error -> error
      _ -> {:error, :invalid_calendar_delay}
    end
  rescue
    _ -> {:error, :invalid_calendar_schedule}
  end

  @doc false
  def start_activated(%{runtime: runtime, id: id, callback: callback, input: input} = root, token) do
    with {:ok, seed} <- checkpoint_seed(runtime, id, input) do
      activation = %{token: token, config: root.config, recovery: root.recovery}

      case start_child(runtime, id, callback, seed, nil, activation) do
        {:error, {:already_started, pid}} -> {:ok, pid}
        result -> result
      end
    end
  end

  defp request(runtime, id, request) do
    case whereis(runtime, id) do
      nil -> {:error, :not_found}
      pid -> request_pid(pid, request, runtime.timeout)
    end
  end

  defp request_pid(pid, {:hibernate, save}, timeout) do
    request_pid(pid, {:hibernate, save, ExAgent.CallTimeout.deadline(timeout)}, timeout)
  end

  defp request_pid(pid, request, timeout) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :delivery_unconfirmed}
  end

  @doc false
  def checkpoint_seed(%{checkpoint_store: nil}, _id, input), do: {:ok, {:input, input}}

  def checkpoint_seed(%{checkpoint_store: %{load: load}} = runtime, id, input) do
    case load.({runtime.partition, id}) do
      {:ok, checkpoint} -> {:ok, {:checkpoint, checkpoint}}
      :not_found -> {:ok, {:input, input}}
      {:error, _} = error -> error
    end
  end

  @doc false
  def validate_checkpoint(%{version: 1, data: _, calendar: calendar}) when is_list(calendar) do
    if Enum.all?(calendar, &calendar_entry?/1), do: :ok, else: {:error, :invalid_checkpoint}
  end

  def validate_checkpoint(_), do: {:error, :invalid_checkpoint}

  defp calendar_entry?({:cron, _, expression, timezone, {type, _}})
       when is_binary(expression) and is_binary(timezone) and is_atom(type),
       do: true

  defp calendar_entry?(_), do: false
end
