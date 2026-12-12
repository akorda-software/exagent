defmodule ExAgent.Memory.ETS do
  @moduledoc stability: :stable
  @moduledoc """
  An in-memory `ExAgent.Memory` backend, per node.

  **Stability — Stable.**

  A GenServer owns a protected named ETS table: reads go straight to the table
  and writes are serialized through the owner, which checks the expected
  version. Versions are opaque positive integers unique within this VM. A new
  owner of the same table name issues fresh versions. Contents are lost when
  the table's owner stops. The library starts a
  default table named `ExAgent.Memory.ETS` (`:ets` in `ExAgent.Memory.tool/2`);
  start more under your own supervisor:

      children = [{ExAgent.Memory.ETS, name: MyApp.Memory}]

      ExAgent.Memory.tool({ExAgent.Memory.ETS, MyApp.Memory}, scope: "team:7")
  """

  @behaviour ExAgent.Memory
  use GenServer

  # Versions stay above the small integers of the original per-owner counter.
  @version_base 0x1_0000_0000_0000_0000

  @doc """
  Start a linked owner and its memory table. The only option, `:name`,
  names both the local process and table, and defaults to this module.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = ExAgent.Options.ets_name!(opts, __MODULE__)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc "Build a child specification with ID `{ExAgent.Memory.ETS, name}`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = ExAgent.Options.ets_name!(opts, __MODULE__)

    %{
      id: {__MODULE__, name},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl GenServer
  def init(name) do
    table = :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])
    {:ok, table}
  end

  @impl ExAgent.Memory
  def validate(table) when is_atom(table) and not is_nil(table), do: :ok
  def validate(_), do: {:error, "the ETS memory config must be the table name"}

  @impl ExAgent.Memory
  def load(table, scope) do
    case :ets.lookup(table, scope) do
      [{^scope, version, files}] -> {:ok, version, files}
      [] -> {:ok, 0, %{}}
    end
  end

  @impl ExAgent.Memory
  def store(table, scope, expected, files) do
    GenServer.call(table, {:store, scope, expected, files})
  end

  @impl ExAgent.Memory
  @doc false
  def erase_scope(table, scope), do: GenServer.call(table, {:erase_scope, scope})

  @impl GenServer
  def handle_call({:store, scope, expected, files}, _from, table) do
    current =
      case :ets.lookup(table, scope) do
        [{^scope, version, _}] -> version
        [] -> 0
      end

    cond do
      current != expected ->
        {:reply, {:error, :conflict}, table}

      files == %{} ->
        :ets.delete(table, scope)
        {:reply, {:ok, 0}, table}

      true ->
        version = @version_base + System.unique_integer([:positive])
        :ets.insert(table, {scope, version, files})
        {:reply, {:ok, version}, table}
    end
  end

  def handle_call({:erase_scope, scope}, _from, table) do
    :ets.delete(table, scope)
    {:reply, :deleted, table}
  end
end
