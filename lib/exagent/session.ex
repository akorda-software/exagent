defmodule ExAgent.Session do
  @moduledoc """
  Single-writer coordination of application state and a participant roster.

  TurnPolicy uses struct state and controls scheduling/admission. Session enforces
  membership and lifecycle. A turn computes one complete coordination transition,
  then checkpoints it once. Change functions should calculate state, not perform
  external effects expecting transactional rollback.

  With Store, successful mutation replies follow save confirmation. Checkpoint
  errors preserve the new state in memory and block further mutations until
  `checkpoint/1` saves it; the change function is never retried. Restore loads
  validated conversation data, not processes or arbitrary executable continuations.
  JSON changes atom keys to strings and does not redact secret content.

  A mutation call that exits without a reply returns `{:error, :result_unconfirmed}`.
  Check the state and revision before repeating a mutation. Process links still
  deliver exit signals to linked callers.
  """
  use GenServer
  require Logger
  import ExAgent.RuntimeIdentity, only: [generate_id: 1]
  alias ExAgent.{Event, PubSub, RuntimeCheckpoint, Store}
  alias ExAgent.Session.{Participant, TurnPolicy, Snapshot, Continuations, StateCodec}
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  @start_options ~w(name policy participants session_id namespace shared_state shared_state_codec
                    observability pubsub metadata continuations store)a

  defmodule State do
    @moduledoc false
    defstruct session_id: nil,
              namespace: nil,
              shared_state: nil,
              shared_state_codec: nil,
              participants: %{},
              policy_mod: nil,
              policy_state: nil,
              current: nil,
              status: :created,
              pubsub: {ExAgent.PubSub.None, []},
              store: nil,
              topic: nil,
              seq: 0,
              metadata: %{},
              snapshot_metadata: nil,
              emitter_id: nil,
              revision: 0,
              checkpoint_error: nil,
              continuation_bindings: %{},
              continuation_state: %{},
              observability: nil

    @type t :: %__MODULE__{}
  end

  @doc """
  Start a Session with shared_state, policy, participants, session_id, pubsub,
  metadata, optional trusted application `namespace` and Store. Namespace must
  match any `Store.scoped/2` descriptor. Live participant refs are supplied by
  the app within the intended namespace; persisted data never resolves processes.
  Store errors/incompatible snapshots fail startup rather than starting empty.
  Malformed option lists and unknown or duplicate keys raise `ArgumentError`
  before starting the process.
  On restore, the saved roster determines membership. Startup participants
  supply live refs and metadata for matching IDs of the same kind. An absent
  ID is ignored unless it has a configured continuation binding, which makes
  startup fail with `{:restore_failed, :snapshot_roster_mismatch}`. Add members
  after restore with `join/2`.
  With a Store, initial participant IDs must be integers or valid UTF-8 strings.
  Metadata must then encode as a JSON object. An invalid value returns
  `{:error, {:restore_failed, :invalid_metadata}}` before loading.
  `shared_state_codec: MyCodec` optionally encodes and restores application
  structs through `ExAgent.Session.StateCodec`, after snapshot validation.
  """
  def start_link(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Session options must be a keyword list")

    {name, opts} =
      case Keyword.validate(opts, @start_options) do
        {:ok, validated} ->
          Keyword.pop(validated, :name)

        {:error, keys} ->
          raise ArgumentError, "unknown or duplicate Session options: #{inspect(keys)}"
      end

    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def child_spec(opts) do
    super(ExAgent.RuntimeIdentity.with_child_id(opts, :session_id, "session_"))
  end

  @spec join(GenServer.server(), Participant.t() | keyword()) :: :ok | {:error, term()}
  def join(session, %Participant{} = p), do: call(session, {:join, p})
  def join(session, opts), do: join(session, Participant.new(opts))

  @spec leave(GenServer.server(), TurnPolicy.id()) :: :ok | {:error, term()}
  def leave(session, id), do: call(session, {:leave, id})

  @spec start(GenServer.server()) :: {:ok, TurnPolicy.id()} | {:error, term()}
  def start(session), do: call(session, :start)

  def current(session), do: GenServer.call(session, :current)
  def participants(session), do: GenServer.call(session, :participants)
  def status(session), do: GenServer.call(session, :status)
  def read_state(session), do: GenServer.call(session, :read_state)

  @spec take_turn(GenServer.server(), TurnPolicy.id(), (term() -> term())) ::
          {:ok, term(), TurnPolicy.id() | :done} | {:error, term()}
  def take_turn(session, id, change), do: call(session, {:take_turn, id, change})

  @spec update_state(GenServer.server(), TurnPolicy.id(), (term() -> term())) ::
          {:ok, term()} | {:error, term()}
  def update_state(session, id, change), do: call(session, {:update_state, id, change})

  @spec end_turn(GenServer.server(), TurnPolicy.id()) ::
          {:ok, TurnPolicy.id() | :done} | {:error, term()}
  def end_turn(session, id), do: call(session, {:end_turn, id})

  @doc "Override the actor while preserving the policy scheduling cursor."
  @spec handoff(GenServer.server(), TurnPolicy.id()) :: {:ok, TurnPolicy.id()} | {:error, term()}
  def handoff(session, id), do: call(session, {:handoff, id})

  @spec pause(GenServer.server()) :: :ok | {:error, term()}
  def pause(session), do: call(session, :pause)

  @spec resume(GenServer.server()) :: :ok | {:error, term()}
  def resume(session), do: call(session, :resume)

  @spec close(GenServer.server()) :: :ok | {:error, term()}
  def close(session), do: call(session, :close)

  @doc "Retry only the unconfirmed save, without invoking a change function."
  @spec checkpoint(GenServer.server()) :: :ok | {:error, term()}
  def checkpoint(session), do: call(session, :checkpoint, :infinity)

  @doc """
  Report the session's identity, status, persistence and continuation state.

  Use `:session_id` and `:namespace` with `ExAgent.Event.session_topic/2`.
  The `:emitter_id` identifies the current process and changes on restart.
  Reading health also checks the session's bound continuations.
  """
  def health(session), do: GenServer.call(session, :health)

  @doc "Query a participant's explicitly bound atomic continuation; no agent execution."
  def continuation(session, id), do: GenServer.call(session, {:continuation, id})

  @doc "Complete a bound terminal run once per lifetime/run using pure host state calculation."
  @spec complete_turn(GenServer.server(), integer() | String.t(), map(), (term() -> term())) ::
          {:ok, term(), TurnPolicy.id() | :done} | {:error, term()}
  def complete_turn(session, id, reference, change),
    do: call(session, {:complete_turn, id, reference, change}, :infinity)

  @doc "Acknowledge a bound local diagnostic explicitly, without running a callback or advancing the turn."
  @spec reconcile_turn(GenServer.server(), integer() | String.t(), map()) ::
          :ok | {:error, term()}
  def reconcile_turn(session, id, witness),
    do: call(session, {:reconcile_turn, id, witness}, :infinity)

  defp call(session, command, timeout \\ 5000) do
    request = {:observed, command, Observability.capture_context()}

    try do
      GenServer.call(session, request, timeout)
    catch
      :exit, _ -> {:error, :result_unconfirmed}
    end
  end

  @impl true
  def init(opts) do
    {mod, policy_opts} = normalize_policy(Keyword.get(opts, :policy, :round_robin))
    participants = Keyword.get(opts, :participants, [])
    id = Keyword.get(opts, :session_id) || generate_id("session_")
    namespace = Keyword.get(opts, :namespace)

    state = %State{
      session_id: id,
      namespace: namespace,
      shared_state: Keyword.get(opts, :shared_state),
      shared_state_codec: Keyword.get(opts, :shared_state_codec),
      policy_mod: mod,
      observability: Keyword.get(opts, :observability),
      pubsub: PubSub.normalize(Keyword.get(opts, :pubsub)),
      metadata: Keyword.get(opts, :metadata, %{}),
      continuation_bindings: Keyword.get(opts, :continuations, %{}),
      emitter_id: generate_id("emitter_")
    }

    with true <-
           is_binary(id) and
             (state.continuation_bindings == %{} or ExAgent.Continuation.Record.text?(id)),
         :ok <- ExAgent.RuntimeIdentity.validate(namespace, id),
         :ok <- StateCodec.validate(state.shared_state_codec),
         store = Store.scoped(Keyword.get(opts, :store), namespace),
         {:ok, snapshot_metadata} <- ExAgent.SnapshotData.prepare_metadata(store, state.metadata),
         state = %{
           state
           | store: store,
             snapshot_metadata: snapshot_metadata,
             topic: Event.session_topic(id, namespace)
         },
         :ok <- validate_roster(participants, state.store),
         :ok <-
           Continuations.bindings(
             state.continuation_bindings,
             Map.new(participants, &{&1.id, &1})
           ),
         {:ok, state} <-
           restore(
             %{state | participants: Map.new(participants, &{&1.id, &1})},
             Keyword.put(policy_opts, :participants, participants)
           ),
         :ok <- validate_actor(state) do
      {:ok, Continuations.refresh(state)}
    else
      false -> {:stop, :invalid_session_id}
      {:error, reason} -> {:stop, {:restore_failed, reason}}
    end
  end

  @impl true
  def handle_call({:observed, command, context}, from, state),
    do: Observability.with_context(context, fn -> handle_call(command, from, state) end)

  def handle_call(:read_state, _from, state), do: {:reply, state.shared_state, state}
  def handle_call(:current, _from, state), do: {:reply, state.current, state}

  def handle_call(:participants, _from, state),
    do: {:reply, Map.values(state.participants), state}

  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call({:continuation, id}, _from, state),
    do: {:reply, Continuations.query(state, id), state}

  def handle_call(:health, _from, state),
    do:
      {:reply,
       %{
         status: state.status,
         persistence: RuntimeCheckpoint.health(state),
         session_id: state.session_id,
         emitter_id: state.emitter_id,
         namespace: state.namespace,
         continuation_blocked: Continuations.blocked(Continuations.refresh(state))
       }, state}

  def handle_call(:checkpoint, _from, state) do
    {reply, state} = RuntimeCheckpoint.retry(state, &Snapshot.new/1)
    {:reply, reply, state}
  end

  def handle_call(_, _from, %{checkpoint_error: error} = state) when not is_nil(error),
    do: {:reply, RuntimeCheckpoint.blocked(state), state}

  def handle_call(command, _from, state) do
    case checked_transition(state, command) do
      {:ok, result, ^state, []} ->
        {:reply, result, state}

      {:ok, result, candidate, events} ->
        case validate_actor(candidate) do
          :ok ->
            {reply, candidate} =
              RuntimeCheckpoint.commit(candidate, :session, result, &Snapshot.new/1)

            candidate =
              Enum.reduce(events, candidate, fn {type, payload}, acc ->
                broadcast(
                  acc,
                  type,
                  Map.put(payload, :persistence, RuntimeCheckpoint.health(acc))
                )
              end)

            {:reply, reply, candidate}

          {:error, _} = error ->
            {:reply, error, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp checked_transition(state, command) do
    current =
      if command == :pause or (command == :resume and state.current != nil),
        do: state,
        else: Continuations.refresh(state)

    except =
      case command do
        {:complete_turn, id, _, _} -> id
        {:reconcile_turn, id, _} -> id
        _ -> nil
      end

    independent? = command in [:pause, :start] or (command == :resume and state.current != nil)

    case if(independent?, do: nil, else: Continuations.blocked(current, except)) do
      nil -> transition(current, command)
      reason -> {:ok, {:error, reason}, current, []}
    end
  end

  defp transition(state, {:reconcile_turn, id, witness}) do
    with :ok <- can_act(state, id),
         {:ok, candidate} <- Continuations.reconcile(state, id, witness),
         do: {:ok, :ok, candidate, []}
  end

  defp transition(state, {:complete_turn, id, reference, change}) do
    with :ok <- can_act(state, id) do
      callback = fn ->
        result = apply_change(state.shared_state, change)

        if Continuations.nonfinal_result?(result),
          do: {:error, :continuation_result_not_final},
          else: result
      end

      case Continuations.complete(state, id, reference, callback) do
        {:ok, shared, candidate} ->
          candidate = %{candidate | shared_state: shared}

          with {:ok, next, events} <- advance(candidate) do
            actor = if next.status == :done, do: :done, else: next.current

            {:ok, {:ok, shared, actor}, next,
             [{:shared_state_updated, %{participant_id: id}} | events]}
          end

        {:blocked, reason, candidate} ->
          {:ok, {:error, reason}, candidate, []}
      end
    end
  end

  defp transition(state, {:join, p}) do
    with :ok <- roster_open(state), :ok <- validate_roster([p], state.store) do
      case Map.get(state.participants, p.id) do
        %Participant{kind: kind} when kind != p.kind ->
          {:error, :participant_kind_mismatch}

        %Participant{} ->
          {:ok, :ok, %{state | participants: Map.put(state.participants, p.id, p)}, []}

        nil ->
          with {:ok, policy} <-
                 policy_call(state, fn -> TurnPolicy.participant_joined(state.policy_state, p) end),
               :ok <- valid_policy(state, policy) do
            candidate = %{
              state
              | participants: Map.put(state.participants, p.id, p),
                policy_state: policy
            }

            {:ok, :ok, candidate, [{:participant_joined, %{participant_id: p.id, kind: p.kind}}]}
          end
      end
    end
  end

  defp transition(state, {:leave, id}) do
    with :ok <- roster_open(state),
         true <- Map.has_key?(state.participants, id),
         {:ok, state} <- Continuations.detach(state, id),
         {:ok, policy} <-
           policy_call(state, fn -> TurnPolicy.participant_left(state.policy_state, id) end),
         :ok <- valid_policy(state, policy) do
      candidate = %{
        state
        | participants: Map.delete(state.participants, id),
          policy_state: policy
      }

      events = [{:participant_left, %{participant_id: id}}]

      cond do
        state.current === id and state.status == :running ->
          with {:ok, next, turn_events} <- advance(%{candidate | current: nil}) do
            {:ok, :ok, next, events ++ turn_events}
          end

        state.current === id ->
          {:ok, :ok, %{candidate | current: nil}, events}

        true ->
          {:ok, :ok, candidate, events}
      end
    else
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp transition(%{status: :created} = state, :start) do
    with {:ok, state, events} <- advance(%{state | status: :running}) do
      result =
        if state.status == :done, do: {:error, :no_participants}, else: {:ok, state.current}

      {:ok, result, state, [{:session_started, %{first: state.current}} | events]}
    end
  end

  defp transition(state, :start), do: {:error, {:already_started, state.status}}

  defp transition(state, {kind, id, change}) when kind in [:take_turn, :update_state] do
    with :ok <- can_act(state, id) do
      result = apply_change(state.shared_state, change)
      candidate = Continuations.refresh(state)

      candidate =
        if Continuations.bound?(state, id) and Continuations.nonfinal_result?(result),
          do: Continuations.result_failed(candidate, id),
          else: candidate

      case Continuations.blocked(candidate) do
        nil -> apply_turn_change(candidate, kind, id, result)
        reason -> {:ok, {:error, reason}, candidate, []}
      end
    end
  end

  defp transition(state, {:end_turn, id}) do
    with :ok <- can_act(state, id), {:ok, candidate, events} <- advance(state) do
      next = if candidate.status == :done, do: :done, else: candidate.current
      {:ok, {:ok, next}, candidate, events}
    end
  end

  defp transition(%{status: status}, {:handoff, _}) when status != :running,
    do: {:error, {:not_running, status}}

  defp transition(state, {:handoff, id}) do
    with :ok <- running(state),
         true <- Map.has_key?(state.participants, id),
         {:ok, outcome} <-
           policy_call(state, fn -> TurnPolicy.handoff(state.policy_state, id, context(state)) end),
         {:ok, policy} <- outcome,
         :ok <- valid_policy(state, policy),
         :ok <- validate_actor(%{state | current: id, policy_state: policy}) do
      {:ok, {:ok, id}, %{state | current: id, policy_state: policy},
       [{:session_turn_changed, %{participant_id: id, via: :handoff}}]}
    else
      false -> {:error, :not_a_participant}
      {:error, _} = error -> error
      _ -> {:error, :invalid_policy_return}
    end
  end

  defp transition(%{status: :running} = state, :pause),
    do: {:ok, :ok, %{state | status: :paused}, [{:session_paused, %{}}]}

  defp transition(state, :pause), do: {:error, {:not_running, state.status}}

  defp transition(%{status: :paused, current: nil} = state, :resume) do
    with {:ok, candidate, events} <- advance(%{state | status: :running}) do
      {:ok, :ok, candidate, [{:session_resumed, %{}} | events]}
    end
  end

  defp transition(%{status: :paused} = state, :resume) do
    with :ok <- validate_actor(state) do
      {:ok, :ok, %{state | status: :running}, [{:session_resumed, %{}}]}
    end
  end

  defp transition(state, :resume), do: {:error, {:not_paused, state.status}}
  defp transition(%{status: :closed} = state, :close), do: {:ok, :ok, state, []}

  defp transition(state, :close),
    do: {:ok, :ok, %{state | status: :closed}, [{:session_closed, %{}}]}

  defp transition(_, _), do: {:error, :invalid_command}

  defp apply_turn_change(state, kind, id, {:ok, shared_state}) do
    candidate = %{state | shared_state: shared_state}
    events = [{:shared_state_updated, %{participant_id: id}}]

    if kind == :update_state do
      {:ok, {:ok, shared_state}, candidate, events}
    else
      with {:ok, candidate, turn_events} <- advance(candidate) do
        next = if candidate.status == :done, do: :done, else: candidate.current
        {:ok, {:ok, shared_state, next}, candidate, events ++ turn_events}
      end
    end
  end

  defp apply_turn_change(_, _, _, {:error, _} = error), do: error

  defp advance(state) do
    with {:ok, outcome} <-
           policy_call(state, fn ->
             TurnPolicy.next_participant(state.policy_state, context(state))
           end) do
      case outcome do
        {:ok, id, policy} ->
          candidate = %{state | current: id, policy_state: policy}

          with :ok <- valid_policy(state, policy), :ok <- validate_actor(candidate) do
            {:ok, candidate, [{:session_turn_changed, %{participant_id: id}}]}
          end

        {:done, policy} ->
          with :ok <- valid_policy(state, policy) do
            {:ok, %{state | current: nil, status: :done, policy_state: policy},
             [{:session_done, %{}}]}
          end

        _ ->
          {:error, :invalid_policy_return}
      end
    end
  end

  defp can_act(state, id) do
    with :ok <- running(state),
         true <- Map.has_key?(state.participants, id),
         {:ok, true} <-
           policy_call(state, fn ->
             TurnPolicy.can_act?(state.policy_state, id, context(state))
           end) do
      :ok
    else
      false -> {:error, :not_your_turn}
      {:ok, false} -> {:error, :not_your_turn}
      {:error, _} = error -> error
      _ -> {:error, :invalid_policy_return}
    end
  end

  defp running(%{status: :running}), do: :ok
  defp running(%{status: :paused}), do: {:error, :paused}
  defp running(state), do: {:error, {:not_running, state.status}}
  defp roster_open(%{status: status}) when status in [:created, :running, :paused], do: :ok
  defp roster_open(state), do: {:error, {:not_running, state.status}}

  defp context(state),
    do: %{shared_state: state.shared_state, participants: Map.values(state.participants)}

  defp valid_policy(%{policy_mod: mod}, %mod{}), do: :ok
  defp valid_policy(_, _), do: {:error, :invalid_policy_state}

  defp policy_call(_state, fun) do
    {:ok, fun.()}
  rescue
    exception -> {:error, {:policy_exception, exception.__struct__}}
  catch
    kind, _ -> {:error, {:policy_failure, kind}}
  end

  defp validate_actor(state) do
    with :ok <- valid_policy(state, state.policy_state) do
      cond do
        is_nil(state.current) and state.status == :running ->
          {:error, :invalid_current}

        is_nil(state.current) ->
          :ok

        not Map.has_key?(state.participants, state.current) ->
          {:error, :invalid_current}

        true ->
          case policy_call(state, fn ->
                 TurnPolicy.can_act?(state.policy_state, state.current, context(state))
               end) do
            {:ok, true} -> :ok
            _ -> {:error, :invalid_current}
          end
      end
    end
  end

  defp apply_change(shared_state, change) do
    case change.(shared_state) do
      {:ok, state} -> {:ok, state}
      {:error, _} = error -> error
      state -> {:ok, state}
    end
  rescue
    exception -> {:error, {:change_exception, exception.__struct__}}
  catch
    kind, _ -> {:error, {:change_failure, kind}}
  end

  defp validate_roster(participants, store) when is_list(participants) do
    if Enum.all?(participants, fn
         %Participant{id: id, kind: kind, metadata: metadata} ->
           participant_id?(id, store) and kind in [:agent, :human] and is_map(metadata)

         _ ->
           false
       end) and length(participants) == MapSet.size(MapSet.new(participants, & &1.id)),
       do: :ok,
       else: {:error, :invalid_participants}
  end

  defp validate_roster(_, _), do: {:error, :invalid_participants}

  defp participant_id?(id, nil), do: not is_nil(id)

  defp participant_id?(id, _store),
    do: is_integer(id) or (is_binary(id) and String.valid?(id))

  defp restore(%{store: nil} = state, opts), do: initialize_policy(state, opts)

  defp restore(state, opts) do
    case Store.load_session_snapshot(state.store, state.session_id) do
      {:error, :not_found} ->
        initialize_policy(state, opts)

      {:error, _} = error ->
        error

      {:ok, raw} ->
        with {:ok, snapshot} <- Snapshot.validate(raw, state.session_id),
             {:ok, participants} <- attach_participants(state, snapshot.participants),
             :ok <- Snapshot.validate_policy(snapshot, state.policy_mod),
             :ok <-
               Continuations.validate_bindings(state, snapshot.continuations, snapshot.version),
             {:ok, shared_state} <-
               StateCodec.load(state.shared_state_codec, snapshot.shared_state) do
          candidate = %{
            state
            | shared_state: shared_state,
              participants: participants,
              current: snapshot.current,
              status: snapshot.status,
              revision: snapshot.revision
          }

          with {:ok, policy} <- Snapshot.restore(snapshot, state.policy_mod, context(candidate)),
               do:
                 Continuations.restore(
                   %{candidate | policy_state: policy},
                   snapshot.continuations,
                   snapshot.version
                 )
        end
    end
  end

  defp initialize_policy(state, opts) do
    with {:ok, policy} <- policy_call(state, fn -> TurnPolicy.init(state.policy_mod, opts) end),
         :ok <- valid_policy(state, policy),
         do: {:ok, %{state | policy_state: policy}}
  end

  defp attach_participants(state, saved) do
    live = state.participants
    saved_map = Map.new(saved, &{&1.id, &1})

    if Enum.all?(live, fn {id, p} ->
         case saved_map[id] do
           nil -> not Continuations.bound?(state, id)
           member -> member.kind == p.kind
         end
       end) do
      {:ok,
       Map.new(saved, fn p ->
         {p.id, Map.get(live, p.id, Participant.new(id: p.id, kind: p.kind))}
       end)}
    else
      {:error, :snapshot_roster_mismatch}
    end
  end

  defp broadcast(state, type, payload) do
    seq = state.seq + 1

    event =
      Event.new(
        type: type,
        seq: seq,
        emitter_id: state.emitter_id,
        source: :session,
        session_id: state.session_id,
        participant_id: Map.get(payload, :participant_id),
        namespace: state.namespace,
        payload: payload,
        metadata: state.metadata
      )

    case PubSub.broadcast(state.pubsub, state.topic, event) do
      :ok -> :ok
      {:error, _} -> Logger.warning("exagent session pubsub broadcast failed")
    end

    %{state | seq: seq}
  end

  defp normalize_policy(:round_robin), do: {ExAgent.Session.TurnPolicy.RoundRobin, []}
  defp normalize_policy(:initiative), do: {ExAgent.Session.TurnPolicy.Initiative, []}
  defp normalize_policy({:initiative, opts}), do: {ExAgent.Session.TurnPolicy.Initiative, opts}
  defp normalize_policy(:supervisor), do: {ExAgent.Session.TurnPolicy.SupervisorPolicy, []}

  defp normalize_policy({:supervisor, opts}),
    do: {ExAgent.Session.TurnPolicy.SupervisorPolicy, opts}

  defp normalize_policy({mod, opts}) when is_atom(mod), do: {mod, opts}
  defp normalize_policy(mod) when is_atom(mod), do: {mod, []}
end
