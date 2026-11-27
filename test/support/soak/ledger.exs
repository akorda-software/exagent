defmodule Soak.Ledger do
  @moduledoc false
  use GenServer

  def start_link(path), do: GenServer.start_link(__MODULE__, path, name: __MODULE__)
  def plan(plan), do: GenServer.call(__MODULE__, {:plan, plan})
  def event(type, fields), do: GenServer.call(__MODULE__, {:event, type, fields})

  def write(reference, key, caller),
    do: GenServer.call(__MODULE__, {:write, reference, key, caller})

  def lookup(key), do: GenServer.call(__MODULE__, {:lookup, key})
  def parked(reference), do: GenServer.call(__MODULE__, {:parked, reference})

  @impl true
  def init(path) do
    {:ok,
     %{file: File.open!(path, [:write, :binary, :raw]), gates: %{}, parked: %{}, effects: %{}}}
  end

  @impl true
  def handle_call({:plan, plan}, _from, state) do
    append!(state, :planned, Map.drop(plan, [:slot]))
    gates = if plan.gate, do: Map.put(state.gates, plan.reference, plan.gate), else: state.gates
    {:reply, :ok, %{state | gates: gates}}
  end

  def handle_call({:event, event, fields}, _from, state) do
    append!(state, event, fields)
    {:reply, :ok, state}
  end

  def handle_call({:write, reference, key, caller}, _from, state) do
    fields = %{reference: reference, key: key, node: node(caller)}
    append!(state, :entered, fields)
    {gate, gates} = Map.pop(state.gates, reference)

    effects =
      if gate == :before do
        state.effects
      else
        # Record every write even when the same logical ID or key already exists.
        append!(state, :effect, fields)
        Map.put_new(state.effects, key, reference)
      end

    parked = if gate, do: Map.put(state.parked, reference, {key, caller}), else: state.parked
    reply = if gate, do: :parked, else: :written
    {:reply, reply, %{state | effects: effects, gates: gates, parked: parked}}
  end

  def handle_call({:lookup, key}, _from, state) do
    reply =
      case Map.fetch(state.effects, key) do
        {:ok, reference} -> {:confirmed, %{"status" => "succeeded", "data" => reference}}
        :error -> :unknown
      end

    {:reply, reply, state}
  end

  def handle_call({:parked, reference}, _from, state),
    do: {:reply, Map.get(state.parked, reference), state}

  defp append!(state, type, fields) do
    entry = Map.merge(fields, %{event: type, timestamp: DateTime.utc_now()})
    :ok = :file.write(state.file, [Jason.encode!(entry), "\n"])
    :ok = :file.sync(state.file)
  end
end
