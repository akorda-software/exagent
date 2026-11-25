defmodule ExAgent.SessionPersistenceTest do
  @moduledoc """
  `ExAgent.Session` checkpoints its coordination state (shared_state + turn
  position + status + roster) to a store and rehydrates on restart — the
  session counterpart to `ExAgent.Server`'s persistence. The live participant
  `ref`s come from the app on restart; only the serializable parts restore.
  """

  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  alias ExAgent.{Session, Store}
  alias ExAgent.Session.{Participant, Snapshot}

  @ets {ExAgent.Store.ETS, ExAgent.Store.ETS}

  describe "snapshot serialize/deserialize round-trip" do
    test "shared_state + policy_state + current survive strict JSON" do
      # Build a real Session.State-shaped snapshot via a live session, then
      # round-trip it through serialize/deserialize.
      {:ok, session} =
        Session.start_link(
          shared_state: %{scene: "tavern", log: ["a", "b"]},
          policy: {:initiative, order: ["rogue", "wizard"]},
          participants: [Participant.new(id: "rogue"), Participant.new(id: "wizard")],
          session_id: "rt-#{unique()}"
        )

      {:ok, "rogue"} = Session.start(session)

      {:ok, _, "wizard"} =
        Session.take_turn(session, "rogue", fn s -> {:ok, %{s | scene: "crypt"}} end)

      state = :sys.get_state(session)
      snap = Snapshot.new(state)
      json = Snapshot.serialize(snap)
      assert byte_size(json) > 0

      assert {:ok, recovered} = Snapshot.deserialize(json)
      assert recovered.session_id == state.session_id
      # Atom keys round-trip as strings (strict JSON); shared_state is a map.
      assert recovered.shared_state["scene"] == "crypt"
      assert recovered.current == "wizard"
      assert recovered.policy_mod == "Elixir.ExAgent.Session.TurnPolicy.Initiative"
      # Decoding produces data; only the host-selected policy reconstructs state.
      refute is_struct(recovered.policy_state)
      assert recovered.policy_state["current"] == "wizard"

      assert {:ok, policy} =
               Snapshot.restore(recovered, state.policy_mod, %{
                 shared_state: recovered.shared_state,
                 participants: Map.values(state.participants)
               })

      assert policy.current == "wizard"
    end

    test "a non-serializable shared_state is refused (strict JSON)" do
      {:ok, session} =
        Session.start_link(
          shared_state: %{oops: fn -> :secret end},
          participants: [Participant.new(id: "a")],
          session_id: "bad-#{unique()}"
        )

      state = :sys.get_state(session)

      assert_raise Protocol.UndefinedError, fn ->
        Snapshot.serialize(Snapshot.new(state))
      end
    end
  end

  describe "rehydrate across a restart (ETS)" do
    test "a supervisor roster must be restorable before the first turn" do
      Process.flag(:trap_exit, true)
      start_supervised!({Store.ETS, table: __MODULE__})
      store = {Store.ETS, __MODULE__}
      participants = Enum.map(["s", "w", "observer"], &Participant.new(id: &1))
      opts = [session_id: "roster", store: store, participants: participants]

      for {supervisor, workers} <- [
            {"s", ["w", "w"]},
            {"s", ["absent"]},
            {"s", ["s"]},
            {"s", "w"},
            {"absent", ["w"]}
          ] do
        policy = [supervisor: supervisor, workers: workers]

        assert_raise ArgumentError, fn ->
          Session.TurnPolicy.SupervisorPolicy.init([participants: participants] ++ policy)
        end

        assert {:error, {:policy_exception, ArgumentError}} =
                 Session.start_link(Keyword.put(opts, :policy, {:supervisor, policy}))

        assert {:error, :not_found} = Store.load_session_snapshot(store, "roster")
      end

      opts = Keyword.put(opts, :policy, {:supervisor, supervisor: "s", workers: ["w"]})
      assert {:ok, first} = Session.start_link(opts)
      assert {:ok, "s"} = Session.start(first)
      assert :ok = Session.join(first, id: "new")
      assert {:ok, "w"} = Session.end_turn(first, "s")
      assert :ok = Session.leave(first, "w")
      assert Session.current(first) == {:ok, "s"}
      GenServer.stop(first)

      # The saved roster and rotation own the next turn after restart.
      assert {:ok, restored} = Session.start_link(Keyword.put(opts, :participants, []))
      assert {:ok, "new"} = Session.end_turn(restored, "s")
      GenServer.stop(restored)
    end

    test "restarting the same child specification restores its generated ID and latest roster" do
      start_supervised!({Store.ETS, table: __MODULE__})
      survivor = Participant.new(id: "y", kind: :agent, ref: self(), metadata: %{label: "host"})

      opts = [
        store: {Store.ETS, __MODULE__},
        shared_state: %{"count" => 0},
        participants: [Participant.new(id: "x"), survivor]
      ]

      {:ok, supervisor} = Supervisor.start_link([{Session, opts}], strategy: :one_for_one)

      try do
        [{{:exagent_session, "session_" <> _} = child, first, :worker, _}] =
          Supervisor.which_children(supervisor)

        assert {:ok, "x"} = Session.start(first)
        assert {:ok, _, "y"} = Session.take_turn(first, "x", fn _ -> {:ok, %{"count" => 1}} end)
        {:ok, %{session_id: id, emitter_id: first_emitter}} = Session.health(first)
        assert "session_" <> _ = id
        assert :ok = Session.leave(first, "x")
        assert :ok = Session.join(first, id: "z")
        assert {:ok, saved} = Store.load_session_snapshot(opts[:store], id)

        assert child == {:exagent_session, id}
        :ok = Supervisor.terminate_child(supervisor, child)
        {:ok, replacement} = Supervisor.restart_child(supervisor, child)
        assert Session.status(replacement) == {:ok, :running}
        assert Session.current(replacement) == {:ok, "y"}
        assert Session.read_state(replacement) == {:ok, %{"count" => 1}}
        assert {:ok, %{session_id: ^id, emitter_id: next_emitter}} = Session.health(replacement)
        refute next_emitter == first_emitter

        assert [^survivor, %Participant{id: "z", kind: :human, ref: nil}] =
                 Enum.sort_by(read_ok!(Session.participants(replacement)), & &1.id)

        assert {:ok, ^saved} = Store.load_session_snapshot(opts[:store], id)
        assert {:ok, "z"} = Session.end_turn(replacement, "y")
      after
        Supervisor.stop(supervisor)
      end
    end

    test "a fresh session restores shared_state + current + status" do
      id = "reh-#{unique()}"
      on_exit(fn -> Store.delete_session_snapshot(@ets, id) end)

      # First session: advance a couple turns.
      {:ok, a} =
        Session.start_link(
          shared_state: %{log: []},
          policy: :round_robin,
          participants: [Participant.new(id: "x"), Participant.new(id: "y")],
          session_id: id,
          store: :ets
        )

      {:ok, "x"} = Session.start(a)
      {:ok, _, "y"} = Session.take_turn(a, "x", fn s -> {:ok, %{s | log: ["x" | s.log]}} end)
      :ok = GenServer.stop(a, :normal)

      # A new session with the same id + store restores everything.
      {:ok, b} =
        Session.start_link(
          shared_state: %{log: []},
          policy: :round_robin,
          participants: [Participant.new(id: "x"), Participant.new(id: "y")],
          session_id: id,
          store: :ets
        )

      # shared_state restored (atom keys → strings via JSON; x's log survived).
      assert read_ok!(Session.read_state(b))["log"] == ["x"]
      # Turn position restored: it's y's turn now.
      assert Session.current(b) == {:ok, "y"}
      assert Session.status(b) == {:ok, :running}

      # It keeps playing from where it left off.
      assert {:ok, _, "x"} =
               Session.take_turn(b, "y", fn s -> {:ok, %{s | "log" => ["y" | s["log"]]}} end)

      assert read_ok!(Session.read_state(b))["log"] == ["y", "x"]

      GenServer.stop(b)
    end

    test "start with a store but no prior snapshot just starts fresh" do
      id = "empty-#{unique()}"
      on_exit(fn -> Store.delete_session_snapshot(@ets, id) end)

      {:ok, session} =
        Session.start_link(
          shared_state: %{log: []},
          policy: :round_robin,
          participants: [Participant.new(id: "a")],
          session_id: id,
          store: :ets
        )

      assert read_ok!(Session.read_state(session)).log == []
      assert {:ok, "a"} = Session.start(session)

      GenServer.stop(session)
    end

    test "rejects participant IDs that cannot be checkpointed without blocking the session" do
      Process.flag(:trap_exit, true)
      id = "roster-#{unique()}"
      on_exit(fn -> Store.delete_session_snapshot(@ets, id) end)
      opts = [session_id: id, store: :ets, participants: [Participant.new(id: 10)]]
      invalid_ids = [{:external, 2}, <<255>>]

      for invalid_id <- invalid_ids do
        invalid_opts = Keyword.put(opts, :participants, [Participant.new(id: invalid_id)])

        assert_raise ArgumentError, ~r/^invalid Session option :participants:/, fn ->
          Session.start_link(invalid_opts)
        end
      end

      assert {:error, :not_found} = Store.load_session_snapshot(@ets, id)
      {:ok, session} = Session.start_link(opts)
      assert {:ok, 10} = Session.start(session)
      assert {:ok, snapshot} = Store.load_session_snapshot(@ets, id)

      assert {:error, :invalid_current} =
               Snapshot.deserialize(Snapshot.serialize(%{snapshot | current: 10.0}))

      for invalid_id <- invalid_ids do
        assert {:error, :invalid_participants} = Session.join(session, id: invalid_id)
      end

      assert {:ok, [%Participant{id: 10}]} = Session.participants(session)
      assert {:ok, %{persistence: %{status: :confirmed, revision: 1}}} = Session.health(session)
      assert :ok = Session.checkpoint(session)
      assert {:ok, ^snapshot} = Store.load_session_snapshot(@ets, id)

      assert :ok = Session.join(session, id: "edición")
      assert {:ok, "edición"} = Session.end_turn(session, 10)
      GenServer.stop(session)

      {:ok, restored} = Session.start_link(opts)
      assert Session.current(restored) == {:ok, "edición"}
      assert {:ok, 10} = Session.end_turn(restored, "edición")
      GenServer.stop(restored)

      {:ok, ephemeral} = Session.start_link(participants: [Participant.new(id: {:external, 2})])
      assert {:ok, {:external, 2}} = Session.start(ephemeral)
      GenServer.stop(ephemeral)
    end

    test "participant refs come from the app on restart (not the snapshot)" do
      # The snapshot stores only ids/kinds; the live agent refs must be
      # re-attached by the app when starting the new session.
      id = "refs-#{unique()}"
      on_exit(fn -> Store.delete_session_snapshot(@ets, id) end)

      {:ok, a} =
        Session.start_link(
          shared_state: %{},
          policy: :round_robin,
          participants: [Participant.new(id: "p", kind: :agent, ref: self())],
          session_id: id,
          store: :ets
        )

      {:ok, "p"} = Session.start(a)
      :ok = GenServer.stop(a, :normal)

      # App re-supplies a new ref (a different pid) for the same participant.
      new_ref = spawn(fn -> :timer.sleep(:infinity) end)
      on_exit(fn -> Process.exit(new_ref, :kill) end)

      {:ok, b} =
        Session.start_link(
          shared_state: %{},
          policy: :round_robin,
          participants: [Participant.new(id: "p", kind: :agent, ref: new_ref)],
          session_id: id,
          store: :ets
        )

      {:ok, [p]} = Session.participants(b)
      assert p.id == "p"
      assert p.ref == new_ref

      GenServer.stop(b)
    end
  end

  defp unique, do: :erlang.unique_integer([:positive])
end
