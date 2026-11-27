defmodule ExAgent.Store.PostgresTest do
  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  # The repo is started once in test_helper.exs; the whole module is skipped
  # (:postgres excluded) when Postgres isn't available.
  @moduletag :postgres

  alias ExAgent.Message.Usage
  alias ExAgent.Server.Snapshot

  alias ExAgent.{
    CheckpointError,
    Continuation,
    Event,
    RunError,
    Runtime,
    RuntimeIdentity,
    Server,
    Store
  }

  alias ExAgent.Models.Test, as: TestModel

  @repo ExAgent.TestRepo
  @store {ExAgent.Store.Postgres, @repo}

  defmodule ScanRepo do
    def query("SELECT EXISTS (" <> _ = sql, params, opts) do
      send(self(), :schema_query)
      ExAgent.TestRepo.query(sql, params, opts)
    end

    def query(sql, params, opts) do
      send(self(), :scan_query)

      with {:ok, result} <- ExAgent.TestRepo.query(sql, params, opts) do
        for [key | fields] <- result.rows do
          bytes = fields |> Enum.filter(&is_binary/1) |> Enum.sum_by(&byte_size/1)
          send(self(), {:scan_row, key, bytes})
        end

        {:ok, result}
      end
    end
  end

  test "Server reports missing SQL 4 and confirms only the saved command after migration" do
    table = "pg_server_headers_#{System.unique_integer([:positive])}"
    config = {@repo, table: table}
    store = {Store.Postgres, config}
    id = "sql4-server"
    namespace = "sql4"
    scoped = Store.scoped(store, namespace)

    for version <- [1, 2],
        sql <- Store.Postgres.migration_sql(:up, version: version, table: table),
        do: @repo.query!(sql)

    on_exit(fn -> @repo.query!("DROP TABLE #{table}") end)

    observer = self()

    model = %TestModel{
      script: [
        fn _, _ ->
          send(observer, :model_called)
          "answer"
        end
      ]
    }

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: model),
         agent_id: id,
         namespace: namespace,
         store: store,
         event_buffer: [max_events: 32, max_bytes: 131_072],
         continuation: %{
           durability: :durable,
           expires_at: nil,
           lease_ms: 60_000,
           definition: %{"id" => "agent", "version" => "1"},
           policy: %{"id" => "policy", "version" => "1"},
           model_ref: %{"id" => "test", "version" => "1"},
           model_codec: %{
             dump: fn model -> {:ok, %{"index" => model.index}} end,
             load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
           }
         }}
      )

    reason = {:store_migration_required, 4}
    diagnostic = %{type: "store_migration_required", version: 4}

    assert {:error, %RunError{reason: {:continuation_checkpoint_failed, ^reason}} = error} =
             Server.chat(server, "hello")

    assert Exception.message(error) =~ "Apply unified ExAgent migration 1"
    assert Exception.message(error) =~ "Store SQL 4"
    assert {:error, :not_found} = Continuation.get(scoped, id)
    assert {:error, %CheckpointError{reason: ^reason, revision: 1}} = Server.checkpoint(server)

    assert {:ok,
            %{
              status: :blocked,
              persistence: %{status: :unconfirmed, error: %{diagnostic: ^diagnostic}}
            }} =
             Server.health(server)

    assert {:ok, %{persistence: %{error: %{reason: :redacted, diagnostic: ^diagnostic}}}} =
             Runtime.info(server)

    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert %Event{type: :run_failed, payload: %{diagnostic: ^diagnostic}} =
             failure = List.last(events)

    assert %{payload: %{diagnostic: ^diagnostic}} = Event.strip_content(failure)
    refute_received :model_called

    assert :ok = Store.Postgres.migrate(@repo, table)
    assert :ok = Server.checkpoint(server)
    assert {:ok, %{revision: 1}} = Continuation.get(scoped, id)
    refute_received :model_called
  end

  test "an unscoped snapshot list fetches only unreserved agent rows" do
    table = "legacy_snapshot_list_test"
    reader = {Store.Postgres, {ScanRepo, table: table}}
    visible = ["", "a", "exagent.scope.v1", "exagent.scope.v2:x", "EXAGENT.SCOPE.V1:x", "é"]
    {:ok, scoped} = ExAgent.RuntimeIdentity.key("other", :agent, "a")
    reserved = [scoped, "exagent.scope.v1:", "exagent.scope.v1:!"]

    assert {:ok, :done} =
             @repo.transaction(fn ->
               @repo.query!(
                 "CREATE TEMP TABLE #{table} (LIKE exagent_snapshots INCLUDING ALL) ON COMMIT DROP"
               )

               for id <- visible ++ reserved do
                 snap = Snapshot.new(agent_id: id)
                 :ok = Store.Postgres.save_agent_snapshot({@repo, table: table}, snap)
               end

               @repo.query!("INSERT INTO #{table} (key, data) VALUES ('session:a', '{}')")

               assert {:ok, result} = Store.list_agent_snapshots(reader)
               assert Enum.sort(Enum.map(result, & &1.agent_id)) == Enum.sort(visible)
               assert_received :scan_query
               refute_received :scan_query

               for id <- visible do
                 key = "agent:" <> id
                 assert_received {:scan_row, ^key, _}
               end

               refute_received {:scan_row, _, _}
               assert {:ok, raw} = Store.Postgres.list_agent_snapshots({@repo, table: table})
               assert Enum.sort(Enum.map(raw, & &1.agent_id)) == Enum.sort(visible ++ reserved)
               @repo.query!("INSERT INTO #{table} (key, data) VALUES ('agent:broken', '{')")
               assert {:error, :invalid_snapshot} = Store.list_agent_snapshots(reader)
               :done
             end)

    assert {:error, %Postgrex.Error{}} = Store.list_agent_snapshots(reader)
  end

  test "a scoped snapshot list reads its rows once and checks their stored IDs" do
    table = "exagent_snapshot_list_test"
    # These encoded prefixes differ only at a base64url underscore (a SQL LIKE wildcard).
    namespace = "%_Ŀ"
    other = "%_ľ"
    store = {Store.Postgres, {@repo, table: table}}
    reader = Store.scoped({Store.Postgres, {ScanRepo, table: table}}, namespace)

    assert {:ok, :done} =
             @repo.transaction(fn ->
               @repo.query!(
                 "CREATE TEMP TABLE #{table} (LIKE exagent_snapshots INCLUDING ALL) ON COMMIT DROP"
               )

               for ns <- [namespace, other, nil] do
                 :ok =
                   Store.save_agent_snapshot(
                     Store.scoped(store, ns),
                     Snapshot.new(agent_id: "one", metadata: %{"owner" => ns})
                   )
               end

               {:ok, own} = ExAgent.RuntimeIdentity.key(namespace, :agent, "one")
               {:ok, bad} = ExAgent.RuntimeIdentity.key(namespace, :agent, "wrong")

               assert {:ok, [%Snapshot{agent_id: "one", metadata: %{"owner" => ^namespace}}]} =
                        Store.list_agent_snapshots(reader)

               assert_received :scan_query
               assert_received {:scan_row, "agent:" <> ^own, _}
               refute_received {:scan_row, _, _}

               @repo.query!(
                 "INSERT INTO #{table} (key, data) SELECT $1, data FROM #{table} WHERE key = $2",
                 ["agent:" <> bad, "agent:" <> own]
               )

               assert {:error, :snapshot_id_mismatch} = Store.list_agent_snapshots(reader)

               assert_received :scan_query
               refute_received :scan_query
               assert_received {:scan_row, "agent:" <> ^own, _}
               assert_received {:scan_row, "agent:" <> ^bad, _}
               refute_received {:scan_row, _, _}
               :done
             end)
  end

  test "run pages seek within one scope before the SQL limit" do
    table = "exagent_scan_projection_test"
    namespace = "review_\"á"
    other = namespace <> "x"
    writer = Store.scoped({Store.Postgres, {@repo, table: table}}, namespace)
    foreign = Store.scoped({Store.Postgres, {@repo, table: table}}, other)
    reader = Store.scoped({Store.Postgres, {ScanRepo, table: table}}, namespace)

    assert {:ok, :done} =
             @repo.transaction(fn ->
               @repo.query!(
                 "CREATE TEMP TABLE #{table} (LIKE exagent_snapshots INCLUDING ALL) ON COMMIT DROP"
               )

               for sql <- Store.Postgres.migration_sql(:up, version: 4, table: table),
                   do: @repo.query!(sql)

               payload = String.duplicate("x", 131_072)

               for n <- 1..8 do
                 :ok =
                   Store.save_agent_snapshot(
                     foreign,
                     Snapshot.new(agent_id: "foreign-#{n}", metadata: %{body: payload})
                   )
               end

               own_keys =
                 for id <- ["first", "second"] do
                   {:ok, _} =
                     Store.transition(
                       writer,
                       :agent,
                       id,
                       :absent,
                       ExAgent.Test.ContinuationFixtures.create(id)
                     )

                   {:ok, encoded} = RuntimeIdentity.key(namespace, :agent, id)
                   {id, "agent:" <> encoded}
                 end

               snapshot = %ExAgent.Session.Snapshot{
                 session_id: "session",
                 participants: [%{id: "h", kind: :human}],
                 status: :running,
                 current: "h",
                 policy_mod: "Example",
                 policy_state: %{}
               }

               :ok = Store.save_session_snapshot(writer, snapshot)

               [{first, first_key}, {second, second_key}] = Enum.sort_by(own_keys, &elem(&1, 1))

               assert {:ok, %{items: [%{id: ^first, status: :ready}], cursor: cursor}} =
                        Continuation.list_runs(reader, limit: 1)

               assert is_binary(cursor) and cursor != first_key
               assert_received :schema_query
               assert_received :scan_query
               assert_received {:scan_row, ^first_key, first_bytes}
               assert_received {:scan_row, ^second_key, second_bytes}
               assert first_bytes in 1..256 and second_bytes in 1..256
               refute_received {:scan_row, _, _}

               wrong_store = Store.scoped({Store.Postgres, {ScanRepo, table: table}}, other)
               assert {:error, :invalid_scan} = Continuation.list_runs(wrong_store, after: cursor)
               assert {:error, :invalid_scan} = Continuation.list_runs(reader, after: first_key)
               refute_received :schema_query
               refute_received :scan_query

               assert {:ok, %{items: [%{id: ^second}], cursor: nil}} =
                        Continuation.list_runs(reader, limit: 1, after: cursor)

               assert_received :schema_query
               assert_received :scan_query
               assert_received {:scan_row, ^second_key, _}
               refute_received {:scan_row, _, _}

               @repo.query!("UPDATE #{table} SET data = $1 WHERE key = $2", [
                 "{broken",
                 second_key
               ])

               assert {:error, :invalid_record} = Continuation.list_runs(reader)

               assert {:error, :invalid_record} =
                        Store.Postgres.verify_run_headers({@repo, table: table})

               :done
             end)
  end

  describe "Postgres — save / load / delete" do
    test "deletes a valid snapshot with escaped NUL data without exposing it to SQL observers" do
      id = unique_id("pg_delete")
      on_exit(fn -> Store.delete_agent_snapshot(@store, id) end)
      marker = "synthetic-snapshot-value"
      snapshot = Snapshot.new(agent_id: id, metadata: %{"example" => marker <> <<0>>})
      assert :ok = Store.save_agent_snapshot(@store, snapshot)
      assert {:ok, ^snapshot} = Store.load_agent_snapshot(@store, id)

      handler = {__MODULE__, make_ref()}
      event = @repo.config()[:telemetry_prefix] ++ [:query]
      :ok = :telemetry.attach(handler, event, &__MODULE__.observe_query/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = Store.delete_agent_snapshot(@store, id)
      assert :ok = Store.delete_agent_snapshot(@store, id)
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, id)
      refute_received {:snapshot_delete_query, _}
    end

    test "round-trips a snapshot keyed by agent_id" do
      id = unique_id("pg_rt")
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

      {:ok, messages} = Snapshot.messages(loaded)
      assert messages == history

      assert :ok = Store.delete_agent_snapshot(@store, id)
      assert {:error, :not_found} = Store.load_agent_snapshot(@store, id)
    end

    test "overwrites the same id and lists entries" do
      a = unique_id("pg_a")
      b = unique_id("pg_b")

      on_exit(fn ->
        Store.delete_agent_snapshot(@store, a)
        Store.delete_agent_snapshot(@store, b)
      end)

      first = Snapshot.new(agent_id: a)
      assert :ok = Store.save_agent_snapshot(@store, first)
      Store.save_agent_snapshot(@store, Snapshot.new(agent_id: b, history: [], usage: nil))

      assert {:ok, snapshots} = Store.list_agent_snapshots(@store)
      ids = Enum.map(snapshots, & &1.agent_id)
      assert a in ids and b in ids

      next =
        Snapshot.new(
          agent_id: a,
          revision: 1,
          history: history(),
          usage: %Usage{input_tokens: 9, output_tokens: 0}
        )

      assert :ok = Store.save_agent_snapshot(@store, next)
      assert :ok = Store.save_agent_snapshot(@store, next)

      for stale <- [first, %{first | revision: 1}, %{next | revision: 3}] do
        assert {:error, :superseded} = Store.save_agent_snapshot(@store, stale)
      end

      assert {:ok, loaded} = Store.load_agent_snapshot(@store, a)

      assert %{
               "input_tokens" => 9,
               "output_tokens" => 0,
               "details" => %{},
               "accounting" => %{"quality" => "reported"}
             } = loaded.usage

      Store.delete_agent_snapshot(@store, a)
      Store.delete_agent_snapshot(@store, b)
    end

    test "persists only JSON-safe state (no closures)" do
      id = unique_id("pg_leak")

      bad = %{Snapshot.new(agent_id: id) | metadata: %{capture: fn -> :secret end}}

      # The adapter's strict codec raises; the Store dispatcher contains it.
      assert {:error, {:exception, %Protocol.UndefinedError{}}} =
               Store.save_agent_snapshot(@store, bad)

      assert {:error, :not_found} = Store.load_agent_snapshot(@store, id)
    end
  end

  def observe_query(_event, _measurements, %{query: "DELETE FROM " <> _} = metadata, owner),
    do: send(owner, {:snapshot_delete_query, metadata})

  def observe_query(_, _, _, _), do: :ok

  describe "Server rehydration via Postgres" do
    test "a killed supervised agent restarts with its history intact" do
      id = unique_id("pg_crash")
      name = :"pg_agent_#{id}"

      {:ok, pid} =
        ExAgent.AgentSupervisor.start_agent(
          agent: ExAgent.new(model: %ExAgent.Models.Test{label: "ok"}, instructions: "be brief"),
          agent_id: id,
          store: @store,
          name: name
        )

      on_exit(fn ->
        ExAgent.Test.TestingAuditRuntime.stop_restarted_agent(pid, name)
        Store.delete_agent_snapshot(@store, id)
      end)

      assert {:ok, _} = ExAgent.Server.chat(name, "turn one")
      assert {:ok, _} = ExAgent.Server.chat(name, "turn two")
      assert length(read_ok!(ExAgent.Server.history(name))) == 4

      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1000
      assert wait_for_restart(name, pid)

      assert Process.whereis(name) != pid
      assert length(read_ok!(ExAgent.Server.history(name))) == 4
    end
  end

  # ---------------------------------------------------------------------------
  defp history do
    {:ok, %{messages: messages}} =
      ExAgent.run(ExAgent.new(model: "test", instructions: "hi"), "hello")

    messages
  end

  defp unique_id(prefix), do: "#{prefix}_#{:erlang.unique_integer([:positive])}"

  # PG-backed restart + rehydrate can take longer under DB contention when the
  # full suite runs concurrently; allow up to ~2s.
  defp wait_for_restart(name, original, tries \\ 400) do
    cond do
      tries <= 0 ->
        false

      Process.whereis(name) not in [nil, original] and restart_ready?(name) ->
        true

      true ->
        Process.sleep(5)
        wait_for_restart(name, original, tries - 1)
    end
  end

  defp restart_ready?(name) do
    try do
      {:ok, %{status: _}} = ExAgent.Server.health(name)
      true
    rescue
      _ -> false
    catch
      :exit, _ -> false
    end
  end
end
