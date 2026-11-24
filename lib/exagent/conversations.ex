defmodule ExAgent.Conversations do
  @moduledoc """
  Supervise temporary, lazily restored conversation Servers on this node.
  Keys are `{namespace, agent_id}` using the same identity rules as Server.
  The `:server` factory receives the key as its first argument.
  """
  use Supervisor
  alias ExAgent.{CallTimeout, Server}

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

    unless Keyword.get(opts, :registry, :local) == :local,
      do: raise(ArgumentError, "expected :local registry")

    partitions = Keyword.get(opts, :partitions, System.schedulers_online())

    config =
      {factory,
       [
         idle_timeout: CallTimeout.validate!(Keyword.get(opts, :idle_timeout, 900_000)),
         hibernate_after: CallTimeout.validate!(Keyword.get(opts, :hibernate_after, 15_000))
       ]}

    children = [
      {Registry,
       keys: :unique, name: registry(name), partitions: partitions, meta: [server: config]},
      {PartitionSupervisor,
       child_spec: DynamicSupervisor, name: partitions_name(name), partitions: partitions}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc "Local registered address of the conversation."
  def via(name, key), do: {:via, Registry, {registry(name), key}}

  @doc "Look up an initialized local owner."
  def whereis(name, key) do
    with pid when is_pid(pid) <- GenServer.whereis(via(name, key)),
         :server <- ExAgent.Runtime.Index.kind(pid) do
      pid
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Return the current owner, or start one. Set create: false to require stored state."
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
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp start_owner(name, {namespace, id} = key, create) do
    with {:ok, {factory, lifecycle}} <- configuration(name) do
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

      options =
        opts
        |> Keyword.merge(lifecycle)
        |> Keyword.merge(
          agent_id: id,
          namespace: namespace,
          name: via(name, key),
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
    :exit, _ -> {:error, :unavailable}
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
  that stopped (idle, superseded or stopped) before reading the request.
  Keep other effects outside it.
  The timeout option bounds activation and waiting for a superseded owner.
  """
  def call(name, key, fun, opts \\ []) when is_function(fun, 1) do
    with {:ok, pid} <- ensure(name, key, opts) do
      ref = Process.monitor(pid)

      try do
        case invoke(fun, pid) do
          {:error, :unavailable} = unavailable ->
            if Process.alive?(pid), do: unavailable, else: retry(name, key, fun, opts)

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

  defp retry(name, key, fun, opts) do
    with {:ok, pid} <- ensure(name, key, opts), do: invoke(fun, pid)
  end

  # Plain GenServer calls (history/1, attach/2) exit when the owner stopped
  # before reading them; give them the non-delivery reply of ServerCall.
  defp invoke(fun, pid) do
    fun.(pid)
  catch
    :exit, {_, {GenServer, :call, [^pid | _]}} = reason ->
      if ExAgent.ServerCall.unread_exit?(reason),
        do: {:error, :unavailable},
        else: :erlang.raise(:exit, reason, __STACKTRACE__)

    :exit, :noproc ->
      {:error, :unavailable}
  end

  @doc """
  Stop the current owner in order. Each queued request and the active turn emit
  `:server_request_cancelled` with reason `"stopped"`, an active caller receives
  `{:error, :result_unconfirmed}`, then `:server_stopped` reports `:stopped` and
  the owner exits with `reason` (default `{:shutdown, :stopped}`). The active
  worker is terminated: a durable continuation restores as its Store left it.
  The temporary child is recreated by the next ensure.
  """
  def stop(name, key, reason \\ {:shutdown, :stopped}) do
    case whereis(name, key) do
      nil -> {:error, :not_found}
      pid -> GenServer.stop(pid, reason)
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
  end

  defp registry(name), do: Module.concat(name, Registry)
  defp partitions_name(name), do: Module.concat(name, Partitions)
end
