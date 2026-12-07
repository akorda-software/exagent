defmodule ExAgent.Coordination.Actors.Topology.Store do
  @moduledoc false
  use GenServer
  alias ExAgent.CallTimeout

  defstruct applied: nil,
            target: nil,
            previous: nil,
            mode: nil,
            stopped: MapSet.new(),
            effects: %{}

  def start_link(runtime), do: GenServer.start_link(__MODULE__, nil, name: name(runtime))
  defp name(runtime), do: {:via, Registry, {runtime.registry, :topology_store}}

  def read(runtime, root, deadline),
    do: call(runtime, {:read, {runtime.partition, root}}, deadline)

  def checkout(runtime, root, topology, opts, mode, deadline) do
    key = {runtime.partition, root}
    ticket = make_ref()

    case call(runtime, {:checkout, key, ticket, topology, opts, mode, deadline}, deadline) do
      {:error, :timeout} = timeout ->
        # A reply can cross the deadline after the store has granted the lease.
        GenServer.cast(name(runtime), {:cancel_checkout, key, ticket})
        timeout

      result ->
        result
    end
  end

  def save(runtime, lease, entry, deadline),
    do: call(runtime, {:save, lease, entry, deadline}, deadline)

  # A completed wave can contain both timely replies and expired tasks. Retain
  # all known replies even when the caller's budget for more effects is zero.
  def checkpoint(runtime, lease, entry),
    do: GenServer.cast(name(runtime), {:checkpoint, lease, entry})

  def release(runtime, lease), do: GenServer.cast(name(runtime), {:release, lease})

  defp call(runtime, message, deadline) do
    GenServer.call(name(runtime), message, CallTimeout.remaining(deadline))
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :runtime_unavailable}
  end

  @impl true
  def init(_), do: {:ok, %{teams: %{}, locks: %{}, refs: %{}}}

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def handle_call({:read, key}, _, state),
    do: {:reply, {:ok, Map.get(state.teams, key, %__MODULE__{})}, state}

  def handle_call({:checkout, key, ticket, topology, opts, mode, deadline}, {caller, _}, state) do
    entry = Map.get(state.teams, key, %__MODULE__{})
    applied = entry.applied
    revision = applied && applied.revision
    expected = Keyword.get(opts, :expected_revision, :any)
    previous = opts[:previous] || entry.previous || applied

    conflict =
      cond do
        expected != :any and expected != revision ->
          :stale_revision

        Map.has_key?(state.locks, key) ->
          :in_progress

        entry.target && entry.target !== topology ->
          :partial_revision

        entry.mode && mode != :reconcile && entry.mode != mode ->
          :partial_revision

        entry.previous && previous !== entry.previous ->
          :previous_revision

        applied && previous !== applied ->
          :previous_revision

        previous && previous.revision == topology.revision && previous !== topology ->
          :revision_mismatch

        applied && applied !== topology && mode != :reconcile ->
          :revision_mismatch

        true ->
          nil
      end

    cond do
      conflict ->
        {:reply,
         {:error, {:conflict, %{reason: conflict, applied: revision, expected: expected}}}, state}

      CallTimeout.remaining(deadline) == 0 or not Process.alive?(caller) ->
        {:reply, {:error, :timeout}, state}

      true ->
        lease = Process.monitor(caller)

        next = %{
          state
          | locks: Map.put(state.locks, key, lease),
            refs: Map.put(state.refs, lease, {key, ticket})
        }

        {:reply, {:ok, lease, %{entry | previous: previous}}, next}
    end
  end

  def handle_call({:save, lease, entry, deadline}, _, state) do
    with {:ok, {key, _ticket}} <- Map.fetch(state.refs, lease),
         true <- CallTimeout.remaining(deadline) > 0 do
      {:reply, :ok, put_entry(state, key, entry)}
    else
      _ -> {:reply, {:error, :timeout}, state}
    end
  end

  @impl true
  def handle_cast({:release, ref}, state), do: {:noreply, unlock(state, ref)}

  def handle_cast({:cancel_checkout, key, ticket}, state) do
    ref = state.locks[key]

    if state.refs[ref] == {key, ticket},
      do: {:noreply, unlock(state, ref)},
      else: {:noreply, state}
  end

  def handle_cast({:checkpoint, ref, entry}, state) do
    case Map.fetch(state.refs, ref) do
      {:ok, {key, _ticket}} -> {:noreply, put_entry(state, key, entry)}
      :error -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, unlock(state, ref)}

  # Entries equal to the default hold nothing: forgetting them bounds the store
  # by the teams with an applied revision or work in flight.
  defp put_entry(state, key, %__MODULE__{} = entry) do
    if entry == %__MODULE__{},
      do: %{state | teams: Map.delete(state.teams, key)},
      else: put_in(state.teams[key], entry)
  end

  defp unlock(state, ref) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        state

      {{key, _ticket}, refs} ->
        Process.demonitor(ref, [:flush])
        %{state | refs: refs, locks: Map.delete(state.locks, key)}
    end
  end
end
