defmodule ExAgent.Coordination.Actors.Ingress do
  @moduledoc false
  use GenServer

  alias ExAgent.{CallTimeout, Telemetry}
  alias ExAgent.Coordination.Actors.Ownership

  def register(runtime, id, callback, parent) do
    with {:ok, gate} <- GenServer.start_link(__MODULE__, {runtime, self(), runtime.max_pending}),
         {%{pid: _}, _} <-
           Registry.update_value(runtime.registry, key(runtime, id), fn _ ->
             %{
               pid: gate,
               callback: callback,
               stop_parent: stop_parent(parent),
               position: System.unique_integer([:positive, :monotonic])
             }
           end) do
      :ok
    end
  end

  defp stop_parent(%{id: id, pid: pid, policy: :stop}), do: {id, pid}
  defp stop_parent(_), do: nil

  def deliver(runtime, id, type, payload, mode) do
    caller = self()
    deadline = CallTimeout.deadline(runtime.timeout)

    result =
      with {:ok, gate} <- target_gate(runtime, id, caller, mode) do
        call_gate(gate, {:deliver, caller, deadline, mode, type, payload}, deadline)
      end

    record(runtime, id, result)
  end

  # `bound` is nil or `{pid, reason}`: the relay is admitted only while `pid`
  # still holds the key, otherwise it is rejected with `reason`.
  def defer(runtime, id, type, payload, target, bound \\ nil) do
    caller = self()
    deadline = CallTimeout.deadline(runtime.timeout)

    result =
      with {:ok, gate} <- target_gate(runtime, id, caller, :relay, bound) do
        call_gate(gate, {:defer, caller, deadline, type, payload, target, runtime, id}, deadline)
      end

    case result do
      :ok -> :ok
      {:error, _} = error -> record(runtime, id, error)
    end
  end

  def valid?(caller, deadline) do
    Process.alive?(caller) and CallTimeout.remaining(deadline) > 0
  end

  def relay({owner, gate}, partition, id, timeout, mode, type, payload) do
    deadline = CallTimeout.deadline(timeout)

    outcome =
      cond do
        not Process.alive?(owner) -> {:error, :source_retired}
        owner == self() -> {:error, :calling_self}
        true -> call_gate(gate, {:deliver, self(), deadline, mode, type, payload}, deadline)
      end

    record(%{partition: partition}, id, outcome)
  end

  def consumable?(:relay, _sender, deadline), do: CallTimeout.remaining(deadline) > 0
  def consumable?(_mode, caller, deadline), do: valid?(caller, deadline)

  defp target_gate(runtime, id, caller, mode, bound \\ nil) do
    with [{actor, %{pid: gate}}] <- Registry.lookup(runtime.registry, key(runtime, id)),
         :ok <- check_bound(actor, bound),
         :ok <- check_target(runtime, actor, caller, mode) do
      {:ok, gate}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp check_bound(_actor, nil), do: :ok
  defp check_bound(actor, {actor, _reason}), do: :ok
  defp check_bound(_actor, {_expected, reason}), do: {:error, reason}

  defp check_target(_runtime, actor, actor, mode) when mode != :relay,
    do: {:error, :calling_self}

  defp check_target(runtime, actor, _caller, _mode) do
    if Ownership.closing?(runtime, actor), do: {:error, :hibernating}, else: :ok
  end

  defp call_gate(gate, request, deadline) do
    remaining = CallTimeout.remaining(deadline)

    if remaining > 0 do
      GenServer.call(gate, request, remaining)
    else
      {:error, :timeout}
    end
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
    :exit, _ -> {:error, :delivery_unconfirmed}
  end

  @impl GenServer
  def init({runtime, actor, max_pending}) do
    # OTP routes the linked parent's exit through terminate/2, including :killed.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       runtime: runtime,
       actor: actor,
       max_pending: max_pending,
       pending: %{}
     }}
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl GenServer
  def handle_call({:deliver, caller, deadline, mode, type, payload}, from, state) do
    cond do
      not valid?(caller, deadline) ->
        {:reply, {:error, :timeout}, state}

      Ownership.closing?(state.runtime, state.actor) ->
        {:reply, {:error, :hibernating}, state}

      map_size(state.pending) >= state.max_pending ->
        {:reply, {:error, :busy}, state}

      true ->
        token = make_ref()
        send(state.actor, {:ingress, token, self(), caller, deadline, mode, type, payload})
        {:noreply, put_in(state.pending[token], {:call, from})}
    end
  end

  def handle_call({:defer, caller, deadline, type, payload, target, runtime, id}, _from, state) do
    cond do
      not valid?(caller, deadline) ->
        {:reply, {:error, :timeout}, state}

      Ownership.closing?(state.runtime, state.actor) ->
        {:reply, {:error, :hibernating}, state}

      map_size(state.pending) >= state.max_pending ->
        {:reply, {:error, :busy}, state}

      true ->
        token = make_ref()
        send(state.actor, {:ingress, token, self(), caller, deadline, :relay, type, payload})
        {:reply, :ok, put_in(state.pending[token], {:defer, caller, target, runtime, id})}
    end
  end

  @impl GenServer
  def handle_info({:ingress_done, token, reply}, state) do
    case Map.pop(state.pending, token) do
      {nil, _} ->
        {:noreply, state}

      {{:call, from}, pending} ->
        GenServer.reply(from, reply)
        {:noreply, %{state | pending: pending}}

      {{:defer, caller, target, runtime, id}, pending} ->
        settle_defer(caller, target, runtime, id, reply)
        {:noreply, %{state | pending: pending}}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.pending, fn
      {_token, {:call, from}} ->
        GenServer.reply(from, {:error, :delivery_unconfirmed})

      {_token, {:defer, caller, target, runtime, id}} ->
        settle_defer(caller, target, runtime, id, {:error, :delivery_unconfirmed})
    end)

    :ok
  end

  defp settle_defer(caller, target, runtime, id, reply) do
    record(runtime, id, reply)

    case reply do
      {:error, reason} -> send(caller, {:directive_rejected, target, reason})
      _ -> :ok
    end
  end

  defp record(runtime, id, result) do
    outcome =
      case result do
        {:error, reason} -> reason
        _ -> :accepted
      end

    Telemetry.execute([:actor, :signal], %{count: 1}, %{
      actor_id: id,
      partition: runtime.partition,
      outcome: outcome
    })

    result
  end

  defp key(runtime, id), do: {:actor, runtime.partition, id}
end
