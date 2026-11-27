defmodule ExAgent.Session do
  @moduledoc stability: :stable
  @moduledoc """
  Single-writer coordination of application state and a participant roster.

  **Stability — Stable.**

  TurnPolicy uses struct state and controls scheduling/admission. Session enforces
  membership and lifecycle. A turn computes one complete coordination transition,
  then checkpoints it once. Change functions should calculate state, not perform
  external effects expecting transactional rollback.

  With Store, successful mutation replies follow save confirmation. Checkpoint
  errors preserve the new state in memory; until `checkpoint/2` saves it, every
  mutation returns `{:error, :checkpoint_pending}` and no change function runs.
  Restore loads validated conversation data, not processes or arbitrary
  executable continuations. JSON changes atom keys to strings and does not
  redact secret content. `health/1` reports `:persistence` with the same shape
  as `ExAgent.Server`.

  Errors keep one meaning each: `{:error, :not_a_participant}` for an id outside
  the roster, `{:error, :not_your_turn}` for a member the policy does not allow
  to act now, and `{:error, :continuation_pending}` while a bound continuation
  waits for `complete_turn/5` or `reconcile_turn/4`; `health/1` names it in
  `:continuation_blocked`.

  Reads return `{:ok, value}` or `{:error, :unavailable}` on owner loss or
  timeout (default 5000 ms). Continuation queries also preserve Store errors.

  Every mutation accepts `:timeout` as its last argument's only option (5000 ms;
  `:infinity` for `checkpoint/2`, `complete_turn/5` and `reconcile_turn/4`).
  `{:error, :unavailable}` means no process had that pid or name, so nothing was
  sent. `{:error, :result_unconfirmed}` means the call was sent and exited without
  a reply: check the state and revision before repeating it. Process links still
  deliver exit signals to linked callers.
  """
  use GenServer
  require Logger
  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{
    Event,
    Handoff,
    PubSub,
    RuntimeCheckpoint,
    RuntimeTask,
    ServerCall,
    ServerPersistence,
    Store
  }

  alias ExAgent.Session.{Participant, TurnPolicy, Snapshot, Continuations, StateCodec}
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Retention.Subject
  alias ExAgent.Runtime.Index

  @start_options ~w(name policy participants session_id namespace shared_state shared_state_codec
                    observability pubsub metadata continuations store event_buffer)a

  defmodule State do
    @moduledoc false
    # Crash reports print callback arguments, including this state, in the stacktrace.
    @derive {Inspect, only: [:session_id, :namespace, :status, :revision]}
    defstruct session_id: nil,
              event_buffer: nil,
              events: ExAgent.Event.Buffer.empty(),
              event_bytes: 0,
              event_count: 0,
              event_floor: 0,
              namespace: nil,
              shared_state: nil,
              shared_state_codec: nil,
              participants: %{},
              policy_mod: nil,
              policy_state: nil,
              current: nil,
              agent_turn: nil,
              status: :created,
              pubsub: {ExAgent.PubSub.None, []},
              store: nil,
              topic: nil,
              seq: 0,
              metadata: %{},
              snapshot_metadata: nil,
              emitter_id: nil,
              revision: 0,
              checkpoint_snapshot: nil,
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

  Option values are validated before starting the process. A malformed list,
  an unknown or duplicate key or an invalid value raises `ArgumentError` naming
  the key, never its value. With a Store, participant IDs must be integers or
  valid UTF-8 strings and metadata must encode as a JSON object.
  `shared_state_codec: MyCodec` optionally encodes and restores application
  structs through `ExAgent.Session.StateCodec`, after snapshot validation.

  Store errors and invalid or incompatible snapshots return
  `{:error, {:restore_failed, reason}}` rather than starting empty.
  On restore, the saved roster determines membership. Startup participants
  supply live refs and metadata for matching IDs of the same kind. An absent
  ID is ignored unless it has a configured continuation binding, which makes
  startup fail with `{:restore_failed, :snapshot_roster_mismatch}`. Add members
  after restore with `join/3`. A policy that fails to initialize a new session
  returns its error unwrapped, such as `{:error, {:policy_exception, module}}`.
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

    GenServer.start_link(__MODULE__, prepare!(opts), name: name)
  end

  @doc """
  Child specification with id `{:exagent_session, session_id}` (or the `:name`),
  restarted only after an abnormal exit like `ExAgent.Server`. A missing
  `:session_id` is generated once so that supervisor restarts restore the same
  session.
  """
  def child_spec(opts) do
    start_opts = ExAgent.RuntimeIdentity.with_child_id(opts, :session_id, "session_")
    id = if Keyword.keyword?(start_opts), do: start_opts[:session_id] || start_opts[:name]

    %{
      id: {:exagent_session, id || make_ref()},
      start: {__MODULE__, :start_link, [start_opts]},
      restart: :transient
    }
  end

  @spec join(GenServer.server(), Participant.t() | keyword(), keyword()) ::
          :ok | {:error, term()}
  def join(session, participant, opts \\ [])

  def join(session, %Participant{} = p, opts), do: call(session, {:join, p}, opts)
  def join(session, participant, opts), do: join(session, Participant.new(participant), opts)

  @spec leave(GenServer.server(), TurnPolicy.id(), keyword()) :: :ok | {:error, term()}
  def leave(session, id, opts \\ []), do: call(session, {:leave, id}, opts)

  @doc """
  Start the turn sequence. Returns `{:ok, :done}` when the policy has no turn to
  give, and `{:error, :no_participants}` without any transition on an empty roster.
  """
  @spec start(GenServer.server(), keyword()) :: {:ok, TurnPolicy.id() | :done} | {:error, term()}
  def start(session, opts \\ []), do: call(session, :start, opts)

  @doc "Read the current participant ID, or nil if there is no current turn."
  @spec current(GenServer.server(), keyword()) :: {:ok, term()} | {:error, :unavailable}
  def current(session, opts \\ []), do: read(session, :current, opts)

  @doc "Read the roster of participants."
  @spec participants(GenServer.server(), keyword()) ::
          {:ok, [Participant.t()]} | {:error, :unavailable}
  def participants(session, opts \\ []), do: read(session, :participants, opts)

  @doc "Read the current lifecycle status."
  @spec status(GenServer.server(), keyword()) :: {:ok, atom()} | {:error, :unavailable}
  def status(session, opts \\ []), do: read(session, :status, opts)

  @doc "Read the current shared state."
  @spec read_state(GenServer.server(), keyword()) :: {:ok, term()} | {:error, :unavailable}
  def read_state(session, opts \\ []), do: read(session, :read_state, opts)

  @spec take_turn(GenServer.server(), TurnPolicy.id(), (term() -> term()), keyword()) ::
          {:ok, term(), TurnPolicy.id() | :done} | {:error, term()}
  def take_turn(session, id, change, opts \\ []),
    do: call(session, {:take_turn, id, change}, opts)

  @spec update_state(GenServer.server(), TurnPolicy.id(), (term() -> term()), keyword()) ::
          {:ok, term()} | {:error, term()}
  def update_state(session, id, change, opts \\ []),
    do: call(session, {:update_state, id, change}, opts)

  @spec end_turn(GenServer.server(), TurnPolicy.id(), keyword()) ::
          {:ok, TurnPolicy.id() | :done} | {:error, term()}
  def end_turn(session, id, opts \\ []), do: call(session, {:end_turn, id}, opts)

  @doc """
  Run a volatile agent turn for the scheduled participant. Set its `:ref`
  to an `ExAgent` definition. Each handoff destination must identify a roster
  agent with the same definition in its `:ref`. The turn policy may refuse a
  transfer through `handoff/3`.

  Returns the result of `ExAgent.run/3`, with the specialist's answer after a
  transfer. On a transfer, the current participant changes before the specialist
  runs. Call `end_turn/3` separately to advance the policy. Other mutations
  during the call return `{:error, :turn_in_progress}`.

  Takes the options of `ExAgent.run/3` and a `:timeout` for waiting for the
  reply (default 5000 ms). Use `:deadline` to bound execution. After a lost
  reply, the result is unconfirmed. Supply any conversation history as
  `:message_history`. This operation requires a Session without a Store or
  continuation bindings.
  """
  @spec chat(GenServer.server(), TurnPolicy.id(), ExAgent.prompt(), keyword()) ::
          {:ok, ExAgent.Result.t()} | {:error, term()}
  def chat(session, id, prompt, opts \\ []) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Session.chat options must be a keyword list")

    {wait, run} = Keyword.split(opts, [:timeout])
    timeout = timeout!(wait, 5_000)
    opts = run |> ExAgent.Run.Config.run_options!("Session.chat") |> ExAgent.Fixture.inherit()
    request = {:agent_chat, id, prompt, Observability.options(opts)}
    ServerCall.call(session, request, timeout, :result_unconfirmed)
  end

  @doc """
  Hand the turn to participant `id`, bypassing the policy's next choice while
  preserving its scheduling cursor; after `id` acts, the policy's order resumes
  from there. The policy may refuse through its optional `handoff/3` callback.
  Emits `:session_turn_changed` with `via: :handoff`.

  Returns `{:ok, id}` or `{:error, reason}`, for example `{:not_running, status}`,
  `:not_a_participant` or `:unsupported_handoff`. `:timeout` bounds the call
  (5000 ms by default).
  """
  @spec handoff(GenServer.server(), TurnPolicy.id(), keyword()) ::
          {:ok, TurnPolicy.id()} | {:error, term()}
  def handoff(session, id, opts \\ []), do: call(session, {:handoff, id}, opts)

  @spec pause(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def pause(session, opts \\ []), do: call(session, :pause, opts)

  @spec resume(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def resume(session, opts \\ []), do: call(session, :resume, opts)

  @spec close(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def close(session, opts \\ []), do: call(session, :close, opts)

  @doc """
  Retry only the unconfirmed save, without invoking a change function.
  Returns `:ok` once nothing is pending or `{:error, %ExAgent.CheckpointError{}}`.
  """
  @spec checkpoint(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def checkpoint(session, opts \\ []), do: call(session, :checkpoint, opts, :infinity)

  @doc """
  Report the session's identity, status, persistence and continuation state.

  Use `:session_id` and `:namespace` with `ExAgent.Event.session_topic/2`.
  The `:emitter_id` identifies the current process and changes on restart.
  Reading health also checks the session's bound continuations.
  `:continuation_blocked` is nil or `%{participant_id: id, reason: reason}`,
  where reason is `:completion_required`, `:unavailable`, `:identity_changed`,
  `:result_not_final` or `:changed_during_callback`.
  """
  @spec health(GenServer.server(), keyword()) :: {:ok, map()} | {:error, :unavailable}
  def health(session, opts \\ []), do: read(session, :health, opts)

  @doc """
  Query a participant's explicitly bound atomic continuation; no agent execution.
  Returns `{:error, :unavailable}` if the Session does not reply.
  """
  @spec continuation(GenServer.server(), TurnPolicy.id(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def continuation(session, id, opts \\ []), do: read(session, {:continuation, id}, opts)

  @doc "Complete a bound terminal run once per lifetime/run using pure host state calculation."
  @spec complete_turn(
          GenServer.server(),
          integer() | String.t(),
          map(),
          (term() -> term()),
          keyword()
        ) :: {:ok, term(), TurnPolicy.id() | :done} | {:error, term()}
  def complete_turn(session, id, reference, change, opts \\ []),
    do: call(session, {:complete_turn, id, reference, change}, opts, :infinity)

  @doc "Acknowledge a bound local diagnostic explicitly, without running a callback or advancing the turn."
  @spec reconcile_turn(GenServer.server(), integer() | String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def reconcile_turn(session, id, witness, opts \\ []),
    do: call(session, {:reconcile_turn, id, witness}, opts, :infinity)

  defp call(session, command, opts, default \\ 5_000) do
    timeout = timeout!(opts, default)
    request = {:observed, command, Observability.capture_context()}
    ServerCall.call(session, request, timeout, :result_unconfirmed)
  end

  defp read(session, request, opts),
    do: ServerCall.read(session, request, timeout!(opts, 5_000))

  defp timeout!(opts, default) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Session call options must be a keyword list")

    case Keyword.validate(opts, timeout: default) do
      {:ok, validated} ->
        ExAgent.CallTimeout.validate!(validated[:timeout])

      {:error, invalid} ->
        raise ArgumentError, "unknown or duplicate Session call options: #{inspect(invalid)}"
    end
  end

  # Values are validated in the caller, so configuration errors raise before a
  # process exists; init only performs Store IO, restore and policy setup.
  defp prepare!(opts) do
    {mod, policy_opts} = policy!(Keyword.get(opts, :policy, :round_robin))
    namespace = opts[:namespace]
    id = generated_id(opts[:session_id])
    bindings = Keyword.get(opts, :continuations, %{})

    case ExAgent.RuntimeIdentity.validate(namespace, id) do
      :ok -> :ok
      {:error, :invalid_namespace} -> invalid!(:namespace, "must be nil or a UTF-8 string")
      {:error, _} -> invalid!(:session_id, "must be a UTF-8 string without the reserved prefix")
    end

    unless bindings == %{} or ExAgent.Continuation.Record.text?(id),
      do: invalid!(:session_id, "must be 1..512 bytes with continuations")

    store = scoped_store!(opts[:store], namespace)
    participants = Keyword.get(opts, :participants, [])

    unless validate_roster(participants, store) == :ok,
      do: invalid!(:participants, "must be unique participants with storable ids")

    codec = opts[:shared_state_codec]

    unless StateCodec.validate(codec) == :ok,
      do: invalid!(:shared_state_codec, "must be nil or a loaded StateCodec module")

    observability = opts[:observability]

    unless observability in [nil, false] or is_struct(observability, Observability),
      do: invalid!(:observability, "must be nil, false or an observability configuration")

    metadata = Keyword.get(opts, :metadata, %{})
    unless is_map(metadata), do: invalid!(:metadata, "must be a map")

    snapshot_metadata =
      case ExAgent.SnapshotData.prepare_metadata(store, metadata) do
        {:ok, prepared} -> prepared
        {:error, _} -> invalid!(:metadata, "must encode as a JSON object with a Store")
      end

    members = Map.new(participants, &{&1.id, &1})

    unless Continuations.bindings(bindings, members) == :ok,
      do: invalid!(:continuations, "must bind roster ids to atomic Store scopes")

    %{
      policy: {mod, Keyword.put(policy_opts, :participants, participants)},
      state: %State{
        event_buffer:
          ExAgent.Event.Buffer.options!(Keyword.get(opts, :event_buffer, false), "Session"),
        session_id: id,
        namespace: namespace,
        shared_state: opts[:shared_state],
        shared_state_codec: codec,
        participants: members,
        policy_mod: mod,
        observability: observability,
        pubsub: pubsub!(opts[:pubsub]),
        store: store,
        topic: Event.session_topic(id, namespace),
        metadata: metadata,
        snapshot_metadata: snapshot_metadata,
        continuation_bindings: bindings,
        emitter_id: generate_id("emitter_")
      }
    }
  end

  defp generated_id(value) when value in [nil, false], do: generate_id("session_")
  defp generated_id(value), do: value

  defp policy!(policy) do
    case normalize_policy(policy) do
      {mod, opts} when is_atom(mod) and not is_nil(mod) ->
        if Keyword.keyword?(opts),
          do: {mod, opts},
          else: invalid!(:policy, "options must be a keyword list")

      _ ->
        invalid!(:policy, "must be a built-in policy name, a module or {module, options}")
    end
  end

  defp scoped_store!(store, namespace) do
    Store.scoped(store, namespace)
  rescue
    FunctionClauseError -> invalid!(:store, "must be nil, :ets, a module or {module, config}")
  end

  defp pubsub!(pubsub) do
    PubSub.normalize(pubsub)
  rescue
    FunctionClauseError ->
      invalid!(:pubsub, "must be nil, :none, :local, a module or {module, config}")
  end

  defp invalid!(key, expectation),
    do: raise(ArgumentError, "invalid Session option #{inspect(key)}: #{expectation}")

  @impl true
  def init(%{state: state, policy: {_mod, policy_opts}}) do
    :ok = Index.track_owner(:session, state.namespace, state.session_id)

    case restore_open(state, policy_opts) do
      {:ok, state} ->
        :ok = Index.register(:session, state.namespace, state.session_id)
        {:ok, Continuations.refresh(state)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:observed, command, context}, from, state),
    do: Observability.with_context(context, fn -> handle_call(command, from, state) end)

  def handle_call({:retention_drain, kind, store, id, fence}, _from, state) do
    if kind == :session and state.namespace == store.namespace and state.session_id == id and
         Subject.same_store?(state.store, store) do
      if Subject.current_fence?(store, kind, id, fence),
        do: {:stop, {:shutdown, :drained}, :ok, state},
        else: {:reply, {:error, :missing_fence}, state}
    else
      {:reply, :different_owner, state}
    end
  end

  def handle_call(:read_state, _from, state), do: {:reply, {:ok, state.shared_state}, state}

  def handle_call({:runtime_info, limit, cursor}, _from, state) do
    reply =
      with {:ok, events} <- ExAgent.Event.Buffer.page(state, cursor, limit) do
        {:ok,
         %{
           version: 1,
           kind: :session,
           session_id: state.session_id,
           namespace: state.namespace,
           status: state.status,
           current: state.current,
           participants: map_size(state.participants),
           revision: state.revision,
           shared_state: %{bytes: ExAgent.Retention.bytes(state.shared_state)},
           events: events,
           process: ExAgent.Runtime.process_stats()
         }}
      end

    {:reply, reply, state}
  end

  def handle_call(:current, _from, state), do: {:reply, {:ok, state.current}, state}

  def handle_call(:participants, _from, state),
    do: {:reply, {:ok, Map.values(state.participants)}, state}

  def handle_call(:status, _from, state), do: {:reply, {:ok, state.status}, state}

  def handle_call({:continuation, id}, _from, state),
    do: {:reply, Continuations.query(state, id), state}

  def handle_call(:health, _from, state),
    do:
      {:reply,
       {:ok,
        %{
          status: state.status,
          persistence: ServerPersistence.snapshot(state),
          session_id: state.session_id,
          emitter_id: state.emitter_id,
          namespace: state.namespace,
          continuation_blocked: Continuations.pending(Continuations.refresh(state))
        }}, state}

  def handle_call(:checkpoint, _from, state) do
    {reply, state} = RuntimeCheckpoint.retry(state, &Snapshot.new/1)
    {:reply, reply, state}
  end

  def handle_call(
        {:agent_handoff, %Handoff{} = target, data},
        {pid, _},
        %{agent_turn: %{pid: pid}} = state
      ) do
    id = target.id

    with %Participant{kind: :agent, ref: definition} when definition === target.agent <-
           Map.get(state.participants, id),
         {:ok, {:ok, ^id}, next, _events} <- transition(state, {:handoff, id}) do
      {:ok, next} = RuntimeCheckpoint.commit(next, :session, :ok, &Snapshot.new/1)

      payload = %{
        participant_id: id,
        via: :model_handoff,
        call_ref: data.call_ref,
        persistence: ServerPersistence.snapshot(next)
      }

      {:reply, :ok, broadcast(next, :session_turn_changed, payload, data.run_id)}
    else
      {:error, reason} -> {:reply, {:error, {:handoff_refused, reason}}, state}
      _ -> {:reply, {:error, {:handoff_refused, :participant_definition_mismatch}}, state}
    end
  end

  def handle_call(_, _from, %{agent_turn: turn} = state) when not is_nil(turn),
    do: {:reply, {:error, :turn_in_progress}, state}

  def handle_call(_, _from, %{checkpoint_error: error} = state) when not is_nil(error),
    do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call({:agent_chat, id, prompt, opts}, from, state) do
    with :ok <- chat_scope(state, opts),
         :ok <- can_act(state, id),
         %Participant{kind: :agent, ref: %ExAgent{} = agent} <- Map.get(state.participants, id) do
      owner = self()

      task =
        RuntimeTask.start(fn ->
          on_handoff = fn target, data ->
            GenServer.call(owner, {:agent_handoff, target, data}, :infinity)
          end

          ExAgent.run_internal(
            agent,
            prompt,
            Keyword.merge(opts, on_handoff: on_handoff, runtime_namespace: state.namespace)
          )
        end)

      {:noreply, %{state | agent_turn: %{pid: task.pid, ref: task.ref, from: from}}}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :participant_without_agent_definition}, state}
    end
  end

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
                  Map.put(payload, :persistence, ServerPersistence.snapshot(acc))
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

  @impl true
  def handle_info({ref, result}, %{agent_turn: %{ref: ref, from: from}} = state) do
    Process.demonitor(ref, [:flush])
    GenServer.reply(from, result)
    {:noreply, %{state | agent_turn: nil}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{agent_turn: %{ref: ref, from: from}} = state) do
    GenServer.reply(from, {:error, :result_unconfirmed})
    {:noreply, %{state | agent_turn: nil}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp chat_scope(state, opts) do
    cond do
      opts[:continuation] || map_size(state.continuation_bindings) > 0 ->
        ExAgent.Continuation.Capabilities.reject(:handoff)

      state.store ->
        {:error, {:unsupported, :session_chat_persistence}}

      true ->
        :ok
    end
  end

  defp checked_transition(state, command) do
    with :ok <- Subject.open?(state.store, :session, state.session_id),
         do: transition_open(state, command)
  end

  defp transition_open(state, command) do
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
      false -> {:error, :not_a_participant}
      {:error, _} = error -> error
    end
  end

  defp transition(%{status: :created, participants: members}, :start)
       when map_size(members) == 0,
       do: {:error, :no_participants}

  defp transition(%{status: :created} = state, :start) do
    with {:ok, state, events} <- advance(%{state | status: :running}) do
      result = if state.status == :done, do: {:ok, :done}, else: {:ok, state.current}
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
      false -> {:error, :not_a_participant}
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

  defp restore_open(state, opts) do
    case Subject.open?(state.store, :session, state.session_id) do
      :ok -> restore(state, opts)
      {:error, reason} -> {:error, {:restore_failed, reason}}
    end
  end

  defp restore(%{store: nil} = state, opts), do: initialize(state, opts)

  defp restore(state, opts) do
    case Store.load_session_snapshot(state.store, state.session_id) do
      {:error, :not_found} ->
        initialize(state, opts)

      {:error, reason} ->
        {:error, {:restore_failed, reason}}

      {:ok, raw} ->
        with {:error, reason} <- restore_snapshot(state, raw),
             do: {:error, {:restore_failed, reason}}
    end
  end

  defp initialize(state, opts) do
    with {:ok, state} <- initialize_policy(state, opts),
         :ok <- validate_actor(state),
         do: {:ok, state}
  end

  defp restore_snapshot(state, raw) do
    with {:ok, snapshot} <- Snapshot.validate(raw, state.session_id),
         {:ok, participants} <- attach_participants(state, snapshot.participants),
         :ok <- Snapshot.validate_policy(snapshot, state.policy_mod),
         :ok <- Continuations.validate_bindings(state, snapshot.continuations, snapshot.version),
         {:ok, shared_state} <- StateCodec.load(state.shared_state_codec, snapshot.shared_state) do
      candidate = %{
        state
        | shared_state: shared_state,
          participants: participants,
          current: snapshot.current,
          status: snapshot.status,
          revision: snapshot.revision
      }

      with {:ok, policy} <- Snapshot.restore(snapshot, state.policy_mod, context(candidate)),
           {:ok, restored} <-
             Continuations.restore(
               %{candidate | policy_state: policy},
               snapshot.continuations,
               snapshot.version
             ),
           :ok <- validate_actor(restored),
           do: {:ok, restored}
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

  defp broadcast(state, type, payload, run_id \\ nil) do
    seq = state.seq + 1

    event =
      Event.new(
        type: type,
        seq: seq,
        emitter_id: state.emitter_id,
        source: :session,
        run_id: run_id,
        root_run_id: run_id,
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

    ExAgent.Event.Buffer.push(%{state | seq: seq}, event)
  end

  @impl true
  def format_status(%{state: state} = status) do
    keys = if is_map(state.shared_state), do: Map.keys(state.shared_state), else: :redacted

    ExAgent.Runtime.format_status(status, %{
      status: state.status,
      participants: map_size(state.participants),
      metadata: Map.keys(state.metadata),
      shared_state: keys
    })
  end

  defp normalize_policy(:round_robin), do: {ExAgent.Session.TurnPolicy.RoundRobin, []}
  defp normalize_policy(:initiative), do: {ExAgent.Session.TurnPolicy.Initiative, []}
  defp normalize_policy({:initiative, opts}), do: {ExAgent.Session.TurnPolicy.Initiative, opts}
  defp normalize_policy(:supervisor), do: {ExAgent.Session.TurnPolicy.SupervisorPolicy, []}

  defp normalize_policy({:supervisor, opts}),
    do: {ExAgent.Session.TurnPolicy.SupervisorPolicy, opts}

  defp normalize_policy({mod, opts}) when is_atom(mod), do: {mod, opts}
  defp normalize_policy(mod) when is_atom(mod), do: {mod, []}
  defp normalize_policy(_), do: :invalid
end
