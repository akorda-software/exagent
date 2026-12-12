defmodule ExAgent.Runtime.Index do
  @moduledoc false
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def register(kind, namespace, id) do
    entry = {namespace, id, System.system_time(:millisecond)}
    {:ok, _} = Registry.register(ExAgent.Runtime.Registry, kind, entry)
    GenServer.call(__MODULE__, {:register, kind, entry})
  end

  def kind(pid) do
    case :ets.lookup(__MODULE__, pid) do
      [{^pid, kind, _, _}] -> kind
      [] -> nil
    end
  end

  def track_owner(_kind, nil, _id), do: :ok

  def track_owner(kind, namespace, id) do
    {:ok, _} =
      Registry.register(ExAgent.Runtime.Registry, {:retention_owner, kind, namespace, id}, nil)

    :ok
  end

  def retention_owners(kind, namespace, id) do
    for {pid, _} <-
          Registry.lookup(ExAgent.Runtime.Registry, {:retention_owner, kind, namespace, id}),
        do: pid
  end

  def list(kinds, opts) do
    namespace =
      if Keyword.has_key?(opts, :namespace),
        do: [{:"=:=", :"$3", {:const, opts[:namespace]}}],
        else: []

    spec = for kind <- kinds, do: {{:"$1", kind, :"$3", :"$4"}, namespace, [:"$_"]}

    case :ets.select(__MODULE__, spec, opts[:limit]) do
      :"$end_of_table" ->
        {:ok, []}

      {rows, _} ->
        {:ok,
         for(
           {pid, kind, ns, {id, time}} <- rows,
           do: %{
             version: 1,
             pid: pid,
             node: node(),
             kind: kind,
             namespace: ns,
             id: id,
             started_at: time
           }
         )}
    end
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    # The Registry owns membership across a restart of the bounded query index.
    for {kind, pid, {_, _, _} = entry} <-
          Registry.select(ExAgent.Runtime.Registry, [{{:_, :_, :_}, [], [:"$_"]}]) do
      insert(pid, kind, entry)
    end

    {:ok, nil}
  end

  @impl true
  def handle_call({:register, kind, entry}, {pid, _}, state) do
    insert(pid, kind, entry)
    {:reply, :ok, state}
  end

  defp insert(pid, kind, {namespace, id, time}) do
    if :ets.insert_new(__MODULE__, {pid, kind, namespace, {id, time}}), do: Process.monitor(pid)
  end

  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, state) do
    :ets.delete(__MODULE__, pid)
    {:noreply, state}
  end
end
