defmodule ExAgent.Conversations do
  @moduledoc """
  Supervise temporary, lazily restored conversation Servers.
  Keys are `{namespace, agent_id}` using the same identity rules as Server.
  The `:server` factory receives the key as its first argument.

  `:registry` names the owners: `:local` (default) on this node, `:global`
  across the connected cluster, or a `{module, opts}` adapter of
  `ExAgent.Conversations.Registry`. A cluster registry requires durable,
  atomic continuations; see that behaviour for the netsplit guarantees.
  Owners start on the node that calls `ensure/3`.
  """
  use Supervisor
  alias ExAgent.{CallTimeout, Server}
  alias ExAgent.Conversations.{GlobalRegistry, LocalRegistry}

  @type key :: {String.t() | nil, String.t()}

  def child_spec(opts), do: super(opts) |> Map.put(:id, Keyword.fetch!(opts, :name))

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @impl true
  def init(opts) do
    opts =
      Keyword.validate!(opts, [
        :name,
        :server,
        :registry,
        :partitions,
        :idle_timeout,
        :hibernate_after
      ])

    name = Keyword.fetch!(opts, :name)
    factory = Keyword.fetch!(opts, :server)

    unless is_function(factory, 1) or
             match?({m, f, a} when is_atom(m) and is_atom(f) and is_list(a), factory),
           do: raise(ArgumentError, "expected a unary :server function or MFA")

    {adapter, adapter_opts} = registry!(Keyword.get(opts, :registry, :local))
    partitions = Keyword.get(opts, :partitions, System.schedulers_online())

    config =
      {factory,
       [
         idle_timeout: CallTimeout.validate!(Keyword.get(opts, :idle_timeout, 900_000)),
         hibernate_after: CallTimeout.validate!(Keyword.get(opts, :hibernate_after, 15_000))
       ], adapter}

    children =
      [
        {Registry,
         keys: :unique, name: registry(name), partitions: partitions, meta: [server: config]}
      ] ++
        adapter.child_specs(name, adapter_opts) ++
        [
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
  def whereis(name, key) do
    with {:ok, {_, _, adapter}} <- configuration(name),
         pid when is_pid(pid) <- adapter.whereis(name, key),
         :server <- kind(pid) do
      pid
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp kind(pid) when node(pid) == node(), do: owner_kind(pid)

  # A cluster registry can name an owner on another node.
  defp kind(pid) do
    :erpc.call(node(pid), __MODULE__, :owner_kind, [pid], 5_000)
  catch
    _, _ -> nil
  end

  @doc false
  def owner_kind(pid), do: if(Process.alive?(pid), do: ExAgent.Runtime.Index.kind(pid))

  @doc false
  def registry_name(name), do: registry(name)

  @doc """
  Return the current owner, or start one. Set `create: false` to require stored state.
  If activation loses its reply, returns `{:error, :result_unconfirmed}`. The owner
  may still finish starting. Look it up with `whereis/2`.
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(name, {namespace, id} = key, opts \\ []) do
    opts = Keyword.validate!(opts, create: true, timeout: 5_000)
    timeout = CallTimeout.validate!(opts[:timeout])
    unless is_boolean(opts[:create]), do: raise(ArgumentError, "expected boolean :create")

    unless ExAgent.RuntimeIdentity.validate(namespace, id) == :ok,
      do: raise(ArgumentError, "invalid conversation key")

    case whereis(name, key) do
      nil -> activate(name, key, opts[:create], timeout)
      pid -> {:ok, pid}
    end
  end

  defp activate(name, key, create, timeout) do
    task =
      Task.Supervisor.async_nolink(ExAgent.TaskSupervisor, fn ->
        try do
          start_owner(name, key, create)
        rescue
          e in ArgumentError -> {:invalid, e}
          error -> {:error, {:start_failed, error}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:invalid, error}} -> raise error
      {:ok, result} -> result
      _ -> {:error, :result_unconfirmed}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp start_owner(name, {namespace, id} = key, create) do
    with {:ok, {factory, lifecycle, adapter}} <- configuration(name) do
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

      options =
        opts
        |> Keyword.merge(lifecycle)
        |> Keyword.merge(
          agent_id: id,
          namespace: namespace,
          name: adapter.via(name, key),
          missing: if(create, do: :create, else: :error)
        )

      spec = Supervisor.child_spec({Server, options}, restart: :temporary)
      supervisor = {:via, PartitionSupervisor, {partitions_name(name), key}}

      case DynamicSupervisor.start_child(supervisor, spec) do
        {:ok, pid} -> {:ok, pid}
        {:error, {:already_started, pid}} -> {:ok, pid}
        {:error, :not_found} = error -> error
        {:error, {:restore_failed, _}} = error -> error
        {:error, reason} -> {:error, {:start_failed, reason}}
      end
    end
  catch
    :exit, _ -> {:error, :result_unconfirmed}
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
  The timeout option bounds activation and waiting for a superseded owner.
  """
  def call(name, key, fun, opts \\ []) when is_function(fun, 1) do
    with {:ok, pid} <- owner_for_call(name, key, opts) do
      ref = Process.monitor(pid)

      try do
        case invoke(fun, pid) do
          {:error, :unavailable} = unavailable ->
            receive do
              {:DOWN, ^ref, :process, ^pid, reason} when reason != :noconnection ->
                retry(name, key, fun, opts)
            after
              0 -> unavailable
            end

          {:error, reason} = error
          when reason == :superseded or
                 (is_struct(reason, ExAgent.RunError) and reason.reason == :superseded) ->
            receive do
              {:DOWN, ^ref, :process, ^pid, {:shutdown, :superseded}} ->
                retry(name, key, fun, opts)

              {:DOWN, ^ref, :process, ^pid, _} ->
                error
            after
              Keyword.get(opts, :timeout, 5_000) -> error
            end

          other ->
            other
        end
      after
        Process.demonitor(ref, [:flush])
      end
    end
  end

  defp owner_for_call(name, key, opts) do
    case ensure(name, key, opts) do
      # Activation may finish later, but the callback has not been invoked.
      {:error, :result_unconfirmed} -> {:error, :unavailable}
      other -> other
    end
  end

  defp retry(name, key, fun, opts) do
    with {:ok, pid} <- owner_for_call(name, key, opts), do: invoke(fun, pid)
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
  Stop the current owner in order. Each queued request and the active turn emit
  `:server_request_cancelled` with reason `"stopped"`, an active caller receives
  `{:error, :result_unconfirmed}`, then `:server_stopped` reports `:stopped` and
  the owner exits with `reason` (default `{:shutdown, :stopped}`). The active
  worker is terminated: a durable continuation restores as its Store left it.
  An absent owner returns `{:error, :unavailable}`. A stop dispatched without
  confirmation returns `{:error, :result_unconfirmed}`. The next ensure can
  recreate a stopped temporary child.
  """
  def stop(name, key, reason \\ {:shutdown, :stopped}) do
    case whereis(name, key) do
      nil -> {:error, :unavailable}
      pid -> GenServer.stop(pid, reason)
    end
  catch
    :exit, _ -> {:error, :result_unconfirmed}
  end

  defp registry(name), do: Module.concat(name, Registry)
  defp partitions_name(name), do: Module.concat(name, Partitions)
end
