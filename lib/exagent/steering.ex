defmodule ExAgent.Steering do
  @moduledoc stability: :candidate
  @moduledoc """
  A handle for live user corrections to one volatile run.

  **Stability — Candidate.**

  Pass `on_steering: fn handle -> send(ui, {:steering, handle}) end` to
  `ExAgent.run/3`, `ExAgent.run_stream/3` or `ExAgent.run_child/4`.
  The callback runs once on admission. Give the handle only to trusted callers.
  Each child needs its own opt-in. A Server exposes `ExAgent.Server.steer_run/3`.
  """
  use GenServer
  alias ExAgent.{Retention, Run}

  @enforce_keys [:pid, :run_id]
  @derive {Inspect, only: [:run_id]}
  defstruct [:pid, :run_id]
  @opaque t :: %__MODULE__{pid: pid(), run_id: String.t()}
  @type receipt :: %{step: pos_integer(), correction_id: String.t()}

  @capacity 8
  @max_bytes 16_384

  @doc """
  Wait for a correction to enter canonical history before the next step's
  request hooks. Returns `{:ok, %{correction_id: id, step: n}}`. Run this on an
  independent process so the run, its tools and its stream consumer can advance.
  A call from the run owner itself returns `{:error, :busy}`.

  Up to eight UTF-8 text corrections of at most 16 KiB each can be outstanding.
  Full returns `{:error, :queue_full}`. A closed run gives
  `{:error, :run_not_active}`. An interrupted application with an unknown
  outcome gives `{:error, :result_unconfirmed}`. Guardrail and retention
  refusals return the underlying reason. An application receipt confirms
  the input to that step, even if a hook answers it or model admission fails.
  """
  @spec correct(t(), String.t()) :: {:ok, receipt()} | {:error, term()}
  def correct(%__MODULE__{} = handle, text) do
    with :ok <- validate(text, @max_bytes) do
      GenServer.call(
        handle.pid,
        {:correct, handle.run_id, Retention.detach_binary(text)},
        :infinity
      )
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] ->
      {:error, :run_not_active}

    :exit, _ ->
      {:error, :result_unconfirmed}
  end

  @doc false
  def with_mailbox(state, nil, fun), do: fun.(state)

  def with_mailbox(state, notify, fun) do
    {:ok, pid} = GenServer.start(__MODULE__, {self(), state.run_id, state.max_payload_bytes})
    handle = %__MODULE__{pid: pid, run_id: state.run_id}

    try do
      notify.(handle)
      fun.(%{state | steering: handle})
    after
      # The mailbox may have died while a final model request was in flight.
      # Its absence must not mask that request's terminal evidence.
      ExAgent.ServerCall.call(pid, :close, :infinity, :result_unconfirmed)
    end
  end

  @doc false
  def take(handle), do: GenServer.call(handle.pid, :take, :infinity)

  @doc false
  def settle(handle, reply), do: GenServer.call(handle.pid, {:settle, reply}, :infinity)

  @impl true
  def init({owner, id, limit}) do
    {:ok,
     %{
       owner: owner,
       monitor: Process.monitor(owner),
       id: id,
       limit: min(limit, @max_bytes),
       pending: [],
       applying: []
     }}
  end

  @impl true
  def handle_call({:correct, _, _}, {owner, _}, %{owner: owner} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:correct, id, text}, from, %{id: id} = state) do
    with :ok <- validate(text, state.limit),
         true <- length(state.pending) + length(state.applying) < @capacity do
      entry = {Run.new_id("correction"), Retention.detach_binary(text), from}
      {:noreply, %{state | pending: [entry | state.pending]}}
    else
      false -> {:reply, {:error, :queue_full}, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:take, {owner, _}, %{owner: owner, applying: []} = state) do
    entries = Enum.reverse(state.pending)
    batch = for {id, text, _} <- entries, do: {id, text}
    waiters = for {id, _, from} <- entries, do: {id, from}
    {:reply, batch, %{state | pending: [], applying: waiters}}
  end

  def handle_call({:settle, reply}, {owner, _}, %{owner: owner} = state) do
    for {id, from} <- state.applying do
      receipt =
        case reply do
          {:ok, step} -> {:ok, %{step: step, correction_id: id}}
          {:error, _} -> reply
        end

      GenServer.reply(from, receipt)
    end

    {:reply, :ok, %{state | applying: []}}
  end

  def handle_call(:close, {owner, _}, %{owner: owner} = state),
    do: {:stop, :normal, :ok, state}

  def handle_call(_, _, state), do: {:reply, {:error, :run_not_active}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    for {_, _, from} <- state.pending, do: GenServer.reply(from, {:error, :run_not_active})
    for {_, from} <- state.applying, do: GenServer.reply(from, {:error, :result_unconfirmed})
    :ok
  end

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, %{})

  defp validate(text, limit) when is_binary(text) do
    cond do
      byte_size(text) > limit ->
        {:error, {:input_too_large, %{bytes: byte_size(text), limit: limit}}}

      text == "" or not String.valid?(text) ->
        {:error, :invalid_prompt}

      true ->
        :ok
    end
  end

  defp validate(_, _), do: {:error, :invalid_prompt}
end
