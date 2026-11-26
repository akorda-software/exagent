defmodule ExAgent.Session.TurnPolicy.SupervisorPolicy do
  @moduledoc stability: :stable
  @moduledoc """
  A coordinator-driven turn order: a **supervisor** participant alternates with
  each worker in turn, forever.

  **Stability — Stable.**

  The sequence is `supervisor, worker[0], supervisor, worker[1], …,
  supervisor, worker[0], …`. This models a "DM" or triage coordinator that
  stays in the loop between every worker action — useful when the supervisor
  must react (narrate, validate, re-route) each time a worker acts. The
  supervisor may also hand off mid-turn via `ExAgent.Session.handoff/3`, or
  delegate sub-tasks via `ExAgent.Coordination.delegation_tool/2`.

      ExAgent.Session.start_link(
        shared_state: %{},
        policy: {:supervisor, supervisor: "dm", workers: ["rogue", "wizard"]},
        participants: [...]
      )

  `:supervisor` defaults to the first participant; `:workers` defaults to every
  other participant.
  Configured roles must belong to the initial roster. Workers must be distinct
  from one another and from the supervisor. An explicit list can omit observers
  and sets the worker order. Participants who join later enter the worker rotation.
  """

  @behaviour ExAgent.Session.TurnPolicy
  alias ExAgent.Session.PolicyCodec

  defstruct supervisor: nil,
            workers: [],
            worker_index: 0,
            emit_supervisor_next: true,
            current: nil

  @type t :: %__MODULE__{
          supervisor: term() | nil,
          workers: [term()],
          worker_index: non_neg_integer(),
          emit_supervisor_next: boolean(),
          current: term() | nil
        }

  @impl true
  def init(opts) do
    participants = Keyword.get(opts, :participants, [])
    ids = Enum.map(participants, & &1.id)

    supervisor =
      case Keyword.get(opts, :supervisor) do
        nil -> List.first(ids)
        id -> id
      end

    workers =
      Keyword.get(opts, :workers) ||
        Enum.reject(ids, &(&1 === supervisor))

    unless PolicyCodec.valid_supervisor_roles?(supervisor, workers, MapSet.new(ids)) do
      raise ArgumentError,
            "supervisor policy roles must be distinct members of the initial roster"
    end

    %__MODULE__{supervisor: supervisor, workers: workers}
  end

  @impl true
  def next_participant(%__MODULE__{} = state, _ctx) do
    cond do
      state.emit_supervisor_next and state.supervisor != nil ->
        {:ok, state.supervisor, %{state | current: state.supervisor, emit_supervisor_next: false}}

      state.workers != [] ->
        idx = rem(state.worker_index, length(state.workers))
        worker = Enum.at(state.workers, idx)

        {:ok, worker,
         %{
           state
           | current: worker,
             worker_index: idx + 1,
             emit_supervisor_next: true
         }}

      state.supervisor != nil ->
        {:ok, state.supervisor, %{state | current: state.supervisor}}

      true ->
        {:done, %{state | current: nil}}
    end
  end

  @impl true
  def can_act?(%__MODULE__{current: current}, id, _ctx),
    do: current != nil and current === id

  @impl true
  def participant_joined(%__MODULE__{workers: workers} = state, %{id: id}) do
    if id === state.supervisor or id in workers do
      state
    else
      %{
        state
        | workers: workers ++ [id],
          worker_index: PolicyCodec.cursor(state.worker_index, length(workers))
      }
    end
  end

  @impl true
  def participant_left(%__MODULE__{workers: workers, worker_index: wi} = state, id) do
    wi = PolicyCodec.cursor(wi, length(workers))
    # Realign `worker_index` so removing a worker before it doesn't skip the
    # next worker pick.
    leaver_at = Enum.find_index(workers, &(&1 === id))
    new_workers = List.delete(workers, id)

    new_worker_index =
      cond do
        is_nil(leaver_at) -> wi
        leaver_at < wi -> max(wi - 1, 0)
        true -> wi
      end

    # If the supervisor left, clear the slot so next_participant doesn't keep
    # emitting a departed id as a ghost.
    new_supervisor = if state.supervisor === id, do: nil, else: state.supervisor
    current = if state.current === id, do: nil, else: state.current

    %__MODULE__{
      state
      | workers: new_workers,
        worker_index: new_worker_index,
        supervisor: new_supervisor,
        current: current
    }
  end

  @impl true
  def handoff(state, id, _ctx), do: {:ok, %{state | current: id}}
end
