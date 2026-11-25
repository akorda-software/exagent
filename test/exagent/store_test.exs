defmodule ExAgent.StoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.Usage
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Server.Snapshot
  alias ExAgent.Store

  defmodule LegacyListing do
    defdelegate list_agent_snapshots(table), to: Store.ETS
    defdelegate load_agent_snapshot(table, key), to: Store.ETS
  end

  defmodule CustomListing do
    def list_agent_snapshots({list, _load}), do: list.()
    def load_agent_snapshot({_list, load}, key), do: load.(key)
  end

  test "an untagged inventory cannot return another namespace's snapshot in its error" do
    {:ok, key} = RuntimeIdentity.key("another-tenant", :agent, "private")
    row = Snapshot.new(agent_id: key, metadata: %{notes: String.duplicate("private", 64_000)})
    adapter = {CustomListing, {fn -> [row] end, fn _ -> flunk("unexpected point read") end}}

    for store <- [adapter, Store.scoped(adapter, "tenant")] do
      reason = Store.list_agent_snapshots(store)
      assert :erlang.external_size(reason) < 64
      assert reason == {:error, :invalid_store_return}
    end
  end

  test "custom inventory requires a confirmed list and propagates scoped point-read failures" do
    {:ok, key} = RuntimeIdentity.key("team", :agent, "id")
    snapshot = Snapshot.new(agent_id: key)
    load = fn ^key -> {:error, :unavailable} end

    for {reply, expected} <- [
          {[], {:error, :invalid_store_return}},
          {{:ok, nil}, {:error, :invalid_store_return}},
          {{:ok, [:broken]}, {:error, :invalid_snapshot}},
          {{:error, :offline}, {:error, :offline}},
          {{:ok, [snapshot]}, {:error, :unavailable}}
        ] do
      store = Store.scoped({CustomListing, {fn -> reply end, load}}, "team")
      assert Store.list_agent_snapshots(store) == expected
    end
  end

  test "each named ETS child registers its own process and owns its table" do
    for adapter <- [Store.ETS, ExAgent.Memory.ETS] do
      for name <- [__MODULE__.First, __MODULE__.Second] do
        pid = start_supervised!({adapter, name: name})
        assert Process.whereis(name) == pid
        assert :ets.info(name, :owner) == pid
        assert adapter.child_spec(name: name).id == {adapter, name}
      end

      for name <- [__MODULE__.First, __MODULE__.Second], do: stop_supervised!({adapter, name})
    end
  end

  test "both ETS owners reject malformed, unknown and duplicate options and invalid names" do
    for adapter <- [Store.ETS, ExAgent.Memory.ETS],
        options <- [
          %{},
          [table: :former],
          [name: :a, name: :b],
          [name: nil],
          [name: :undefined],
          [name: "invalid"],
          [name: {:global, :a}]
        ],
        fun <- [&adapter.start_link/1, &adapter.child_spec/1] do
      assert_raise ArgumentError, fn -> fun.(options) end
    end
  end

  test "ETS owners refuse names whose table already belongs to another process" do
    name = __MODULE__.ExistingTable
    :ets.new(name, [:named_table])

    for adapter <- [Store.ETS, ExAgent.Memory.ETS] do
      assert {:error, _} = start_supervised({adapter, name: name})
      assert :ets.info(name, :owner) == self()
      assert Process.whereis(name) == nil
    end
  end

  test "public unscoped ETS listings retain short IDs and every visible bag object" do
    ids = ["", "a", "exagent.scope.v1", "exagent.scope.v2:x"]
    {:ok, scoped_id} = RuntimeIdentity.key("other", :agent, "a")
    reserved = [scoped_id, "exagent.scope.v1:", "exagent.scope.v1:!"]

    for type <- [:ordered_set, :set, :bag, :duplicate_bag] do
      table = :ets.new(:mixed, [type, :private])

      for id <- ids ++ reserved do
        :ets.insert(table, {{:agent, id}, Snapshot.serialize(Snapshot.new(agent_id: id))})
      end

      second = {{:agent, "a"}, Snapshot.serialize(Snapshot.new(agent_id: "a", revision: 2))}
      :ets.insert(table, [second, second, {{:agent, "broken"}, "{"}, {{:session, "skip"}, "{}"}])

      assert {:error, :invalid_snapshot} = Store.list_agent_snapshots({Store.ETS, table})
      :ets.delete(table, {:agent, "broken"})
      assert {:ok, visible} = Store.list_agent_snapshots({Store.ETS, table})
      assert {:ok, ^visible} = Store.list_agent_snapshots({LegacyListing, table})
      assert MapSet.new(visible, & &1.agent_id) == MapSet.new(ids)
      expected_count = Map.fetch!(%{ordered_set: 1, set: 1, bag: 2, duplicate_bag: 3}, type)
      assert Enum.count(visible, &(&1.agent_id == "a")) == expected_count
      assert {:ok, all} = Store.ETS.list_agent_snapshots(table)
      assert Enum.any?(all, &(&1.agent_id == scoped_id))
    end
  end

  test "reserved values are never read by an unscoped ETS listing" do
    table = :ets.new(:mixed, [:set, :private])
    store = {Store.ETS, table}
    assert :ok = Store.save_agent_snapshot(store, Snapshot.new(agent_id: "visible"))
    {:ok, scoped_id} = RuntimeIdentity.key("other", :agent, "id")

    :ets.insert(table, [
      {{:agent, scoped_id}, :bad_bytes},
      {{:agent, "exagent.scope.v1:!"}, :bad_bytes}
    ])

    assert {:ok, [%Snapshot{agent_id: "visible"}]} = Store.list_agent_snapshots(store)

    :ets.insert(table, {{:agent, "visible"}, :bad_bytes})
    assert {:error, :invalid_snapshot} = Store.list_agent_snapshots(store)
    :ets.delete(table)

    for target <- [store, Store.scoped(store, "team")] do
      assert {:error, :unavailable} = Store.list_agent_snapshots(target)
    end

    assert {:error, :unavailable} = Store.ETS.list_agent_snapshots(table)
  end

  test "scoped ETS listings select physical agent keys before reading row data" do
    for type <- [:set, :ordered_set, :bag, :duplicate_bag] do
      table = :ets.new(:scoped_snapshots, [type, :private])

      for namespace <- ["a", "ab", "abc", "é\"\\"] do
        {:ok, key} = RuntimeIdentity.key(namespace, :agent, "")
        :ets.insert(table, {{:agent, key}, Snapshot.serialize(Snapshot.new(agent_id: key))})
      end

      for namespace <- ["a", "ab", "abc", "é\"\\"] do
        scoped = Store.scoped({Store.ETS, table}, namespace)
        oracle = Store.scoped({LegacyListing, table}, namespace)
        assert {:ok, [%Snapshot{agent_id: ""}]} = selected = Store.list_agent_snapshots(scoped)
        assert Store.list_agent_snapshots(oracle) == selected
      end

      if type in [:bag, :duplicate_bag] do
        {:ok, key} = RuntimeIdentity.key("a", :agent, "")
        :ets.insert(table, {{:agent, key}, "invalid JSON"})

        for mod <- [Store.ETS, LegacyListing] do
          assert {:error, :invalid_snapshot} =
                   Store.list_agent_snapshots(Store.scoped({mod, table}, "a"))
        end
      end
    end
  end

  test "a damaged neighboring ETS row does not interrupt a scoped listing" do
    table = :ets.new(:mixed_snapshots, [:ordered_set, :private])
    scoped = Store.scoped({Store.ETS, table}, "local")
    assert :ok = Store.save_agent_snapshot(scoped, Snapshot.new(agent_id: "kept"))
    {:ok, foreign} = RuntimeIdentity.key("other", :agent, "kept")
    {:ok, mismatched} = RuntimeIdentity.key("local", :agent, "swapped")
    {:ok, session} = RuntimeIdentity.key("local", :session, "session")
    prefix = RuntimeIdentity.namespace_prefix("local")
    bytes = Snapshot.serialize(Snapshot.new(agent_id: foreign))

    :ets.insert(table, [
      {{:agent, foreign}, :corrupt_value},
      {{:agent, prefix <> "!"}, bytes},
      {{:agent, session}, bytes},
      {{:session, session}, bytes},
      {{:agent, "legacy"}, :corrupt_value}
    ])

    assert {:ok, [%Snapshot{agent_id: "kept"}]} = Store.list_agent_snapshots(scoped)
    :ets.insert(table, {{:agent, mismatched}, bytes})
    assert {:error, :snapshot_id_mismatch} = Store.list_agent_snapshots(scoped)
    :ets.insert(table, {{:agent, mismatched}, "{}", :unexpected_column})
    assert {:error, :invalid_snapshot} = Store.list_agent_snapshots(scoped)
    :ets.insert(table, {{:agent, mismatched}, ~s({"record_version":1})})
    assert {:error, :invalid_record} = Store.list_agent_snapshots(scoped)
  end

  # The app starts ExAgent.Store.ETS owning the public table named
  # ExAgent.Store.ETS. Tests share it but use unique agent_ids for isolation.
  @table ExAgent.Store.ETS
  @store {ExAgent.Store.ETS, @table}

  defmodule DeleteProxy do
    def delete_agent_snapshot(callback, id), do: callback.(:agent, id)
    def delete_session_snapshot(callback, id), do: callback.(:session, id)
  end

  test "snapshot deletes report backend errors even when the delete already took effect" do
    store = {Store.ETS, :ets.new(:snapshots, [:set, :private])}
    id = "conversation"
    agent = Snapshot.new(agent_id: id)

    session = %ExAgent.Session.Snapshot{
      session_id: id,
      status: :created,
      participants: [],
      policy_mod: "ExamplePolicy",
      policy_state: %{}
    }

    assert :ok = Store.save_agent_snapshot(store, agent)
    assert :ok = Store.save_session_snapshot(store, session)

    for {kind, load, delete} <- [
          {:agent, &Store.load_agent_snapshot/2, &Store.delete_agent_snapshot/2},
          {:session, &Store.load_session_snapshot/2, &Store.delete_session_snapshot/2}
        ] do
      assert {:ok, _} = load.(store, id)

      for {reply, expected} <- [
            {{:ok, "OK"}, {:error, :invalid_store_return}},
            {{:error, :unavailable}, {:error, :unavailable}}
          ] do
        assert delete.({DeleteProxy, fn ^kind, ^id -> reply end}, id) == expected
      end

      lose_reply = fn ^kind, ^id ->
        assert {:ok, _} = load.(store, id)
        :ok = delete.(store, id)
        exit(:reply_lost)
      end

      assert {:error, {:exit, :reply_lost}} = delete.({DeleteProxy, lose_reply}, id)
      assert {:error, :not_found} = load.(store, id)
    end
  end

  describe "normalize/1" do
    test "nil means no store" do
      assert Store.normalize(nil) == nil
    end

    test ":ets resolves to the default ETS table" do
      assert Store.normalize(:ets) == {ExAgent.Store.ETS, ExAgent.Store.ETS}
    end

    test "{module, config} and bare module pass through" do
      assert Store.normalize({MyStore, [:x]}) == {MyStore, [:x]}
      assert Store.normalize(MyStore) == {MyStore, []}
    end
  end

  describe "ETS — save / load / delete" do
    @tag :capture_log
    test "round-trips a snapshot keyed by agent_id" do
      id = unique_id("rt")
      on_exit(fn -> Store.delete_agent_snapshot(@store, id) end)
      history = history()

      snap =
        Snapshot.new(
          agent_id: id,
          history: history,
          usage: %Usage{input_tokens: 2, output_tokens: 3},
          metadata: %{scene: "tavern"}
        )

      assert :ok = Store.save_agent_snapshot(@store, snap)
      assert {:ok, loaded} = Store.load_agent_snapshot(@store, id)
      assert loaded.agent_id == id

      assert %{
               "input_tokens" => 2,
               "output_tokens" => 3,
               "details" => %{},
               "accounting" => %{"quality" => "reported"}
             } = loaded.usage

      assert loaded.metadata == %{"scene" => "tavern"}

      # The stored history round-trips back into Message structs.
      {:ok, messages} = Snapshot.messages(loaded)
      assert messages == history
      assert loaded == %{snap | metadata: %{"scene" => "tavern"}}

      assert :ok = Store.delete_agent_snapshot(@store, id)
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, id)
    end

    test "load on a missing id returns :not_found" do
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, unique_id("missing"))
    end

    test "snapshot CAS accepts a successor and exact retry and rejects a stale writer" do
      id = unique_id("overwrite")
      on_exit(fn -> Store.delete_agent_snapshot(@store, id) end)
      history = history()

      assert %{snapshot_cas: true} = Store.capabilities(@store)
      first = Snapshot.new(agent_id: id)
      assert :ok = Store.save_agent_snapshot(@store, first)

      next =
        Snapshot.new(
          agent_id: id,
          revision: 1,
          history: history,
          usage: %Usage{input_tokens: 9, output_tokens: 0}
        )

      assert :ok = Store.save_agent_snapshot(@store, next)
      assert :ok = Store.save_agent_snapshot(@store, next)

      for stale <- [first, %{first | revision: 1}, %{next | revision: 3}] do
        assert {:error, :superseded} = Store.save_agent_snapshot(@store, stale)
      end

      assert {:ok, loaded} = Store.load_agent_snapshot(@store, id)

      assert %{
               "input_tokens" => 9,
               "output_tokens" => 0,
               "details" => %{},
               "accounting" => %{"quality" => "reported"}
             } = loaded.usage

      {:ok, messages} = Snapshot.messages(loaded)
      assert messages == history

      Store.delete_agent_snapshot(@store, id)
    end
  end

  describe "ETS — isolation & listing" do
    test "two agents are stored independently and both appear in list" do
      a = unique_id("iso-a")
      b = unique_id("iso-b")

      on_exit(fn ->
        Store.delete_agent_snapshot(@store, a)
        Store.delete_agent_snapshot(@store, b)
      end)

      Store.save_agent_snapshot(@store, Snapshot.new(agent_id: a, history: [], usage: nil))
      Store.save_agent_snapshot(@store, Snapshot.new(agent_id: b, history: [], usage: nil))

      assert {:ok, snapshots} = Store.list_agent_snapshots(@store)
      ids = Enum.map(snapshots, & &1.agent_id)
      assert a in ids and b in ids

      # Deleting one doesn't touch the other.
      Store.delete_agent_snapshot(@store, a)
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, a)
      assert {:ok, _} = Store.load_agent_snapshot(@store, b)

      Store.delete_agent_snapshot(@store, b)
    end
  end

  describe "ETS — portability is enforced" do
    test "only a top-level record_version identifies an atomic envelope" do
      table = :ets.new(:snapshot_envelope, [:private])
      store = {Store.ETS, table}
      snapshot = Snapshot.new(agent_id: "envelope", metadata: %{"record_version" => nil})
      assert :ok = Store.save_agent_snapshot(store, snapshot)
      assert {:ok, ^snapshot} = Store.load_agent_snapshot(store, snapshot.agent_id)

      # The extra key is valid in JSON and decodes to "record_version".
      "{" <> fields = Snapshot.serialize(snapshot)
      bytes = ~S({"record\u005fversion":null,) <> fields
      assert {:ok, ^snapshot} = Snapshot.deserialize(bytes)
      key = {:agent, snapshot.agent_id}
      :ets.insert(table, {key, bytes})

      assert {:error, :atomic_record_required} =
               Store.load_agent_snapshot(store, snapshot.agent_id)

      assert {:error, :atomic_record_required} = Store.save_agent_snapshot(store, snapshot)
      assert [{^key, ^bytes}] = :ets.lookup(table, key)
    end

    test "an unreadable candidate preserves the last readable revision" do
      table = :ets.new(:snapshot_validation, [:set, :private])

      for namespace <- [nil, "tenant"] do
        store = Store.scoped({Store.ETS, table}, namespace)
        agent = Snapshot.new(agent_id: "saved", revision: 1)
        assert :ok = Store.save_agent_snapshot(store, agent)

        for {field, value, reason} <- [
              {:message_history, "[3]", :invalid_history},
              {:provider_state, 7, :invalid_provider_state},
              {:saved_at, "9999-12-31T23:00:00-05:00", :invalid_timestamp}
            ] do
          candidate = Map.put(%{agent | revision: 2}, field, value)
          assert {:error, ^reason} = Store.save_agent_snapshot(store, candidate)
          assert {:ok, ^agent} = Store.load_agent_snapshot(store, agent.agent_id)
        end

        session = %ExAgent.Session.Snapshot{
          session_id: "saved",
          policy_mod: "ExamplePolicy",
          policy_state: %{},
          participants: [],
          status: :created,
          revision: 1
        }

        assert :ok = Store.save_session_snapshot(store, session)
        legacy = %{session | version: 1, policy_state: %{"__struct__" => session.policy_mod}}

        assert {:error, :invalid_policy_version} =
                 Store.save_session_snapshot(store, %{legacy | revision: 2, policy_version: 0})

        assert {:ok, ^session} = Store.load_session_snapshot(store, session.session_id)
      end

      key = {:agent, "atomic"}
      bytes = ~s({"record_version":1})
      :ets.insert(table, {key, bytes})
      candidate = Snapshot.new(agent_id: "atomic")

      assert {:error, :invalid_history} =
               Store.save_agent_snapshot({Store.ETS, table}, %{candidate | message_history: "[3]"})

      assert {:error, :atomic_record_required} =
               Store.save_agent_snapshot({Store.ETS, table}, candidate)

      assert [{^key, ^bytes}] = :ets.lookup(table, key)
    end

    test "save refuses a snapshot carrying a closure (and stores nothing)" do
      id = unique_id("leak")

      bad =
        %{Snapshot.new(agent_id: id) | metadata: %{capture: fn -> :secret end}}

      # The strict JSON path must refuse to persist non-serializable state.
      assert {:error, {:exception, _}} = Store.save_agent_snapshot(@store, bad)

      # And nothing was persisted.
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, id)
    end

    test "string metadata is preserved; a rejected pid cannot replace the prior snapshot" do
      id = unique_id("pid")
      on_exit(fn -> Store.delete_agent_snapshot(@store, id) end)

      good =
        Snapshot.new(
          agent_id: id,
          history: [],
          metadata: %{"api_key" => "SYNTHETIC_STORED_STRING"}
        )

      assert :ok = Store.save_agent_snapshot(@store, good)
      assert {:ok, ^good} = Store.load_agent_snapshot(@store, id)

      bad = %{Snapshot.new(agent_id: id) | metadata: %{owner: self()}}
      assert {:error, {:exception, _}} = Store.save_agent_snapshot(@store, bad)
      assert {:ok, ^good} = Store.load_agent_snapshot(@store, id)
    end
  end

  # ---------------------------------------------------------------------------
  defp history, do: ExAgent.Test.TestingAuditRuntime.history()

  defp unique_id(prefix), do: "#{prefix}_#{:erlang.unique_integer([:positive])}"
end
