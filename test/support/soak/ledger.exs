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

  def response(reference, key, evidence, caller),
    do: GenServer.call(__MODULE__, {:response, reference, key, evidence, caller})

  def evidence(key), do: GenServer.call(__MODULE__, {:evidence, key})

  @impl true
  def init(path) do
    {:ok,
     %{
       file: File.open!(path, [:write, :binary, :raw]),
       gates: %{},
       parked: %{},
       effects: %{},
       responses: %{}
     }}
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

  def handle_call({:response, reference, {run_id, call_id} = key, evidence, caller}, _from, state) do
    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary(evidence, [:deterministic])) |> Base.encode16()

    parked? = state.gates[reference] == :model
    fields = %{run_id: run_id, call_id: call_id, digest: digest}
    fields = if parked?, do: Map.put(fields, :reference, reference), else: fields
    append!(state, :model_response, fields)

    # The controller outlives the peers. Retain the exact scripted answer only
    # for the recovery window, and never choose between duplicate answers.
    Process.send_after(self(), {:expire, key}, 300_000)
    responses = Map.update(state.responses, key, {:ok, evidence, digest}, fn _ -> :duplicate end)
    state = %{state | responses: responses}

    if parked? do
      parked = Map.put(state.parked, reference, {key, caller})
      {:reply, :parked, %{state | gates: Map.delete(state.gates, reference), parked: parked}}
    else
      {:reply, :written, state}
    end
  end

  def handle_call({:evidence, key}, _from, state),
    do: {:reply, Map.get(state.responses, key, :unknown), state}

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

  @impl true
  def handle_info({:expire, key}, state),
    do: {:noreply, %{state | responses: Map.delete(state.responses, key)}}

  defp append!(state, type, fields) do
    entry = Map.merge(fields, %{event: type, timestamp: DateTime.utc_now()})
    :ok = :file.write(state.file, [Jason.encode!(entry), "\n"])
    :ok = :file.sync(state.file)
  end
end
