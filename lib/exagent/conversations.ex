defmodule ExAgent.Conversations do
  @moduledoc stability: :stable
  @moduledoc """
  Supervise temporary, lazily restored conversation Servers.
  Keys are `{namespace, agent_id}` using the same identity rules as Server.
  The `:server` factory receives the key as its first argument.

  **Stability — Stable.**

  `:registry` names the owners: `:local` (default) on this node, `:global`
  across the connected cluster, or a `{module, opts}` adapter of
  `ExAgent.Conversations.Registry`. A cluster registry requires durable,
  atomic continuations; see that behaviour for the netsplit guarantees.
  Owners start on the node that calls `ensure/3`.

  Each manager on a node shares one cold activation per key and accepts up to
  `:max_activations` distinct cold keys at a time (16 by default, in 1..1024).
  `:max_activation_waiters` caps callers awaiting each key (128 by default,
  in 1..1024, including the first caller).
  `:factory_timeout` bounds preparation of the Server options (5,000 ms by
  default, in 1..4294967295). Server initialization has its own lifecycle.
  Owners that are already initialized bypass this budget.
  """
  use Supervisor
  alias ExAgent.{CallTimeout, Options, Server, ServerCall}
  alias ExAgent.Conversations.{Activation, GlobalRegistry, LocalRegistry}
  require CallTimeout

  @type key :: {String.t() | nil, String.t()}

  @label "Conversations"

  def child_spec(opts) do
    opts = options!(opts)
    super(opts) |> Map.put(:id, opts[:name])
  end

  @doc """
  Start a manager with a local registered atom `:name` and a `:server` factory.
  The factory is a unary function or an MFA that receives the key before its
  extra arguments. Invalid options raise `ArgumentError` in the caller.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts = options!(opts)
    name = opts[:name]
    factory = opts[:server]
    partitions = Keyword.get(opts, :partitions, System.schedulers_online())
    activation = Keyword.take(opts, [:max_activations, :max_activation_waiters, :factory_timeout])

    lifecycle = [
      idle_timeout: CallTimeout.validate!(opts[:idle_timeout]),
      hibernate_after: CallTimeout.validate!(opts[:hibernate_after])
    ]

    {adapter, adapter_opts} = registry!(opts[:registry])
    config = {factory, lifecycle, adapter}

    Supervisor.start_link(__MODULE__, {name, partitions, activation, config, adapter_opts},
      name: name
    )
  end

  defp options!(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        [
          :name,
          :server,
          :partitions,
          registry: :local,
          max_activations: 16,
          max_activation_waiters: 128,
          factory_timeout: 5_000,
          idle_timeout: 900_000,
          hibernate_after: 15_000
        ],
        [:name, :server]
      )

    name = opts[:name]

    Options.check!(
      is_atom(name) and name not in [nil, false, true, :undefined],
      @label,
      :name,
      "a local registered atom"
    )

    Options.check!(factory?(opts[:server]), @label, :server, "a unary function or MFA")

    partitions = Keyword.get(opts, :partitions, System.schedulers_online())

    Options.check!(
      is_integer(partitions) and partitions > 0,
      @label,
      :partitions,
      "a positive integer"
    )

    for limit <- [:max_activations, :max_activation_waiters] do
      Options.check!(opts[limit] in 1..1024, @label, limit, "an integer in 1..1024")
    end

    timeout = opts[:factory_timeout]

    Options.check!(
      CallTimeout.is_finite_timeout(timeout) and timeout > 0,
      @label,
      :factory_timeout,
      "an integer in 1..4294967295 milliseconds"
    )

    opts
  end

  defp factory?({module, fun, args}) when is_atom(module) and is_atom(fun) and is_list(args),
    do: not List.improper?(args)

  defp factory?(factory), do: is_function(factory, 1)

  @impl true
  def init({name, partitions, activation, {_, _, adapter} = config, adapter_opts}) do
    gate = :atomics.new(1, [])

    children =
      [
        {Registry,
         keys: :unique,
         name: registry(name),
         partitions: partitions,
         meta: [server: config, drain_gate: gate]}
      ] ++
        adapter.child_specs(name, adapter_opts) ++
        [
          {Activation,
           {activations_name(name), partitions_name(name), activation, gate,
            &prepare_owner(name, &1)}},
          {PartitionSupervisor,
           child_spec: DynamicSupervisor, name: partitions_name(name), partitions: partitions}
        ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp registry!(:local), do: {LocalRegistry, []}
  defp registry!(:global), do: {GlobalRegistry, []}

  defp registry!({mod, opts} = registry) when is_atom(mod) and is_list(opts) do
    _ = Code.ensure_loaded(mod)

    if Enum.all?([child_specs: 2, via: 2, whereis: 2, scope: 0], fn {f, a} ->
         function_exported?(mod, f, a)
       end) and mod.scope() in [:node, :cluster],
       do: registry,
       else: raise(ArgumentError, "expected an ExAgent.Conversations.Registry adapter")
  end

  defp registry!(_),
    do: raise(ArgumentError, "expected :local, :global or a {module, opts} :registry")

  @doc "Registered address of the conversation in the configured registry."
  def via(name, key) do
    case configuration(name) do
      {:ok, {_, _, adapter}} -> adapter.via(name, key)
      {:error, :unavailable} -> raise ArgumentError, "unknown Conversations #{inspect(name)}"
    end
  end

  @doc "Look up an initialized owner, on this node or, with a cluster registry, another."
  def whereis(name, key), do: ready_owner(name, key, 5_000)

  defp ready_owner(name, key, timeout, deadline \\ :infinity) do
    with {:ok, {_, _, adapter}} <- configuration(name),
         pid when is_pid(pid) <- registered_owner(adapter, name, key, deadline),
         :server <- kind(pid, min(timeout, CallTimeout.remaining(deadline))) do
      pid
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # Both built-in registries look up the owner in local ETS.
  defp registered_owner(adapter, name, key, deadline)
       when adapter in [LocalRegistry, GlobalRegistry] or deadline == :infinity,
       do: adapter.whereis(name, key)

  defp registered_owner(adapter, name, key, deadline) do
    ServerCall.bounded_lookup(fn -> adapter.whereis(name, key) end, deadline)
  end

  defp kind(pid, _timeout) when node(pid) == node(), do: owner_kind(pid)
  defp kind(_pid, 0), do: nil

  # A cluster registry can name an owner on another node.
  defp kind(pid, timeout) do
    :erpc.call(node(pid), __MODULE__, :owner_kind, [pid], min(5_000, timeout))
  catch
    _, _ -> nil
  end

  @doc false
  def owner_kind(pid), do: if(Process.alive?(pid), do: ExAgent.Runtime.Index.kind(pid))

  @doc false
  def registry_name(name), do: registry(name)

  @doc """
  Return the current owner, or share a cold activation of the key.
  Set `create: false` to restore only. It can use an owner initialized by
  another caller, but it cannot start a conversation without stored state.
  When a restore-only activation finds no state, only callers that allow
  creation continue to the creation attempt.

  `:timeout` (5,000 ms) bounds owner lookup and the wait for activation
  with one deadline. Expiry returns `{:error, :result_unconfirmed}`.
  An activation already requested may still finish. Look up its owner
  with `whereis/2`. A start with an unconfirmed acknowledgement keeps its
  reservation while the supervisor may still initialize the owner.

  A missing or draining manager returns `{:error, :unavailable}`. A new key at
  capacity returns `{:error, {:start_failed, :activation_capacity}}`.
  A full wait queue for the key returns
  `{:error, {:start_failed, :activation_queue_full}}` immediately.
  If option preparation exceeds the manager's `:factory_timeout`, callers
  receive `{:error, {:start_failed, :factory_timeout}}`.
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(name, {_, _} = key, opts \\ []) do
    {create, timeout} = activation_options!(key, opts)
    ensure_owner(name, key, create, CallTimeout.deadline(timeout), timeout == 0)
  end

  @doc stability: :candidate
  @doc candidate_variants: [:fork_limit]
  @doc """
  Create `new_id` in the source conversation's scoped Store and namespace.

  The source is a Server address or `{scoped_store, source_id}` for cold access.
  Pass the original root run ID as `:at`. The branch includes the settled turn
  with that ID, its prior accepted rows and its historical tool results. It starts
  with zero accumulated usage, `forked_from` snapshot metadata and a fresh C7
  journal on its first new run. The source and its branches share retention.

  Forking requires the built-in supervised ETS or PostgreSQL Store. The
  destination must be a fresh ID. An existing destination returns
  `{:error, :destination_exists}`; an unresolved effect in the selected prefix
  returns `{:error, :open_effects}`. A snapshot without C7 may copy historical
  unknown returns from earlier failed turns into a later settled turn's prefix.
  The family shares 64 branch slots. Once full, this call returns
  `{:error, :fork_limit}`. Use `discard_fork/2` to release unused branches.

  A live source accepts `:timeout` for acknowledgement. Check the destination
  before repeating an unconfirmed fork. The host authorizes both identities and
  can activate the new ID with `ensure/3` using `create: false`.
  """
  @spec fork(GenServer.server() | {ExAgent.Store.t(), String.t()}, String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def fork(source, new_id, opts) do
    opts =
      Options.validate!(opts, "Conversations.fork", [:at, timeout: CallTimeout.default()], [:at])

    Options.check!(
      ExAgent.Continuation.Record.text?(opts[:at]),
      "Conversations.fork",
      :at,
      "a root run ID"
    )

    with {:ok, {receipt, _, _, _}} <- branch(source, new_id, {:after, opts[:at]}, opts[:timeout]),
         do: {:ok, receipt}
  end

  @doc stability: :candidate
  @doc candidate_variants: [:fork_in_use, :fork_retained_references]
  @doc """
  Discard an unused branch in an authorized scoped Store and free its slot.

  Quiesce the branch on every node before discarding it. Only the initial
  fork snapshot with no owner or admissions is eligible. The Store checks
  that its inventory references are still present elsewhere in the family.
  The discarded ID is sealed. Other family members retain their data and
  share the original retention boundary.

  A live or changed branch returns `{:error, :fork_in_use}`. A branch with
  unique inventory references returns `{:error, :fork_retained_references}`.
  Erase the family with `ExAgent.Retention.erase/3` to remove used branches.
  """
  @spec discard_fork(ExAgent.Store.scoped(), String.t()) :: :ok | {:error, term()}
  def discard_fork(store, id) do
    {store, :agent, id} =
      ExAgent.Retention.Subject.validate!(store, :agent, id, "Conversations.discard_fork")

    ExAgent.Server.Fork.discard(store, id, :current)
  end

  @doc false
  def branch(source, new_id, cut, timeout) do
    unless ExAgent.Continuation.Record.text?(new_id),
      do: raise(ArgumentError, "expected a destination ID of 1–512 UTF-8 bytes")

    branch_from(source, new_id, cut, CallTimeout.validate!(timeout))
  end

  defp branch_from({%ExAgent.Store.Scope{} = store, id}, new_id, cut, _) do
    with {:ok, {receipt, prompt, generation}} <-
           ExAgent.Server.Fork.create(store, id, new_id, cut),
         do: {:ok, {receipt, prompt, store, generation}}
  end

  defp branch_from(server, new_id, cut, timeout),
    do: ServerCall.call(server, {:fork_history, new_id, cut}, timeout, :result_unconfirmed)

  defp activation_options!({namespace, id}, opts) do
    opts = Keyword.validate!(opts, create: true, timeout: CallTimeout.default())
    timeout = CallTimeout.validate!(opts[:timeout])
    unless is_boolean(opts[:create]), do: raise(ArgumentError, "expected boolean :create")

    unless ExAgent.RuntimeIdentity.validate(namespace, id) == :ok,
      do: raise(ArgumentError, "invalid conversation key")

    {opts[:create], timeout}
  end

  defp ensure_owner(name, key, create, deadline, immediate?) do
    with :ok <- admission_open(name) do
      find_or_activate(name, key, create, deadline, immediate?)
    end
  end

  @doc false
  def admission_open(name) do
    case Registry.meta(registry(name), :drain_gate) do
      {:ok, gate} -> if Activation.draining?(gate), do: {:error, :unavailable}, else: :ok
      :error -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp find_or_activate(name, key, create, deadline, immediate?) do
    result =
      case ready_owner(name, key, :infinity, deadline) do
        nil -> Activation.await(activations_name(name), key, create, deadline)
        pid -> {:ok, pid}
      end

    case result do
      {:invalid, error} ->
        raise error

      {:ok, _} ->
        if immediate? or CallTimeout.remaining(deadline) != 0,
          do: result,
          else: {:error, :result_unconfirmed}

      _ ->
        result
    end
  end

  defp prepare_owner(name, key) do
    # A previous activation may have completed between lookup and reservation.
    with {:ok, {factory, lifecycle, adapter}} <- configuration(name) do
      case adapter.whereis(name, key) do
        nil ->
          opts = prepare_options(key, factory, lifecycle, adapter, name)
          {:start, fn create, launch -> start_child(opts, create, launch) end}

        pid when is_pid(pid) ->
          {:owner, fn -> existing_owner(pid) end}
      end
    end
  end

  defp prepare_options({namespace, id} = key, factory, lifecycle, adapter, name) do
    opts =
      case factory do
        {m, f, args} -> apply(m, f, [key | args])
        fun -> fun.(key)
      end

    unless Keyword.keyword?(opts) and Keyword.get(opts, :agent_id, id) == id and
             Keyword.get(opts, :namespace, namespace) == namespace,
           do:
             raise(
               ArgumentError,
               "conversation Server options must match namespace and agent_id"
             )

    # A registry shared by nodes is best effort: only an atomic, durable
    # continuation Store arbitrates two owners of one conversation.
    if adapter.scope() == :cluster and
         not (match?(%{durability: :durable}, Keyword.get(opts, :continuation)) and
                match?(
                  %{continuation: :atomic, durability: :durable},
                  ExAgent.Store.capabilities(Keyword.get(opts, :store))
                )),
       do:
         raise(
           ArgumentError,
           "a cluster registry requires a durable :continuation on an atomic, durable Store"
         )

    opts
    |> Keyword.merge(lifecycle)
    |> Keyword.merge(agent_id: id, namespace: namespace, name: adapter.via(name, key))
  end

  defp start_child(options, create, launch) do
    options = Keyword.put(options, :missing, if(create, do: :create, else: :error))
    spec = Supervisor.child_spec({Server, options}, restart: :temporary)

    case launch.(spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, :unavailable} = error -> error
      {:error, {:already_started, pid}} -> existing_owner(pid)
      {:error, :not_found} = error -> error
      {:error, {:restore_failed, _}} = error -> error
      {:error, reason} -> {:error, {:start_failed, reason}}
    end
  end

  defp existing_owner(pid) do
    # Another node may have registered its name while still restoring.
    if kind(pid, 5_000) == :server do
      {:ok, pid}
    else
      with {:ok, _} <- Server.health(pid),
           :server <- kind(pid, 5_000) do
        {:ok, pid}
      else
        _ -> {:error, :result_unconfirmed}
      end
    end
  end

  defp configuration(name) do
    case Registry.meta(registry(name), :server) do
      {:ok, _} = ok -> ok
      :error -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @doc """
  Apply one Server operation. The callback may be invoked a second time after
  non-delivery or a pre-execution writer fence. Non-delivery includes an owner
  that explicitly discarded the unread request during termination. The exit
  reason alone cannot establish non-delivery.
  Keep other effects outside it.
  To submit a keyed turn, mint its `Server.new_admission_key/1` before building
  the callback and capture it in the closure. The callback and any caller retry
  then identify the same logical turn.
  One `:timeout` (5,000 ms) covers lookup, activation and any wait or retry
  for a replacement owner. An expired budget skips the retry. The callback
  runs in the caller and uses the Server operation's own timeout.
  """
  def call(name, key, fun, opts \\ []) when is_function(fun, 1) do
    {create, timeout} = activation_options!(key, opts)
    deadline = CallTimeout.deadline(timeout)

    with {:ok, pid} <- owner_for_call(name, key, create, deadline, timeout == 0) do
      ref = Process.monitor(pid)

      try do
        case invoke(fun, pid) do
          {:error, :unavailable} = unavailable ->
            receive do
              {:DOWN, ^ref, :process, ^pid, reason} when reason != :noconnection ->
                retry(name, key, fun, create, deadline, unavailable)
            after
              0 ->
                # Local death can be visible before this monitor's signal arrives.
                if node(pid) == node() and not Process.alive?(pid),
                  do: retry(name, key, fun, create, deadline, unavailable),
                  else: unavailable
            end

          {:error, reason} = error
          when reason == :superseded or
                 (is_struct(reason, ExAgent.RunError) and reason.reason == :superseded) ->
            receive do
              {:DOWN, ^ref, :process, ^pid, {:shutdown, :superseded}} ->
                retry(name, key, fun, create, deadline, error)

              {:DOWN, ^ref, :process, ^pid, _} ->
                error
            after
              CallTimeout.remaining(deadline) -> error
            end

          other ->
            other
        end
      after
        Process.demonitor(ref, [:flush])
      end
    end
  end

  defp owner_for_call(name, key, create, deadline, immediate?) do
    case ensure_owner(name, key, create, deadline, immediate?) do
      # Activation may finish later, but the callback has not been invoked.
      {:error, :result_unconfirmed} -> {:error, :unavailable}
      other -> other
    end
  end

  defp retry(name, key, fun, create, deadline, previous) do
    if CallTimeout.remaining(deadline) == 0 do
      previous
    else
      with {:ok, pid} <- owner_for_call(name, key, create, deadline, false), do: invoke(fun, pid)
    end
  end

  # Server operations return their own receipts. A raw OTP exit from the
  # callback cannot prove non-delivery and must never trigger reactivation.
  defp invoke(fun, pid) do
    fun.(pid)
  catch
    :exit, {_, {GenServer, :call, [^pid | _]}} -> {:error, :result_unconfirmed}
    :exit, :noproc -> {:error, :result_unconfirmed}
  end

  @doc """
  Stop the current owner. It stops its active worker, cancels queued requests,
  emits `:server_stopped`, and exits with `:reason` (default `{:shutdown, :stopped}`).
  An active caller receives `{:error, :result_unconfirmed}` and a durable
  continuation restores as its Store left it.

  `:ok` confirms that the owner exited and resolved every queued cancellation
  with a live key. An unresolved queued cancellation emits
  `:server_request_cancelled` with unconfirmed persistence. The owner still exits.
  If the stop or any of these writes lacks confirmation, the caller receives
  `{:error, :result_unconfirmed}`. After reopening, check the original key with
  `ExAgent.Server.receipt/3`.

  The relative `:timeout` (5,000 ms by default) includes owner lookup. An absent
  owner or a lookup that expires before dispatch returns `{:error, :unavailable}`.
  """
  @spec stop(atom(), key(), keyword()) :: :ok | {:error, :unavailable | :result_unconfirmed}
  def stop(name, key, opts \\ []) do
    opts =
      Options.validate!(opts, "Conversations.stop",
        reason: {:shutdown, :stopped},
        timeout: CallTimeout.default()
      )

    timeout = CallTimeout.validate!(opts[:timeout])
    ServerCall.stop(&ready_owner(name, key, &1), opts[:reason], timeout)
  end

  @doc """
  Drain this node's conversation manager before stopping its supervisor.

  The manager refuses new operations through `ensure/3` and `call/4` with
  `{:error, :unavailable}`. Local owners stop taking new turns, finish the
  current one, and cancel queued turns with the usual receipts. A successful
  turn releases its C7 claim at its regular checkpoint. The node scope
  applies with both local and cluster registries.

  `:ok` confirms the local owners exited with their persistence and queued
  cancellations confirmed. A missing manager returns
  `{:error, :unavailable}`. If the relative `:timeout` (default 5,000 ms)
  expires after dispatch, or an owner cannot confirm cleanup, the caller
  receives `{:error, :result_unconfirmed}`. A dispatched drain continues
  after the caller stops waiting. Repeat the call to await the same drain.
  Start a new manager to reopen admission.
  """
  @spec drain(atom(), keyword()) :: :ok | {:error, :unavailable | :result_unconfirmed}
  def drain(name, opts \\ []) do
    timeout = CallTimeout.from_opts!(opts, "Conversations.drain")

    ServerCall.call(
      activations_name(name),
      {:drain, CallTimeout.deadline(timeout)},
      timeout,
      :result_unconfirmed
    )
  end

  defp registry(name), do: Module.concat(name, Registry)
  defp activations_name(name), do: Module.concat(name, Activations)
  defp partitions_name(name), do: Module.concat(name, Partitions)
end
