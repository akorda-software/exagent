defmodule ExAgent.Store.PostgresTest do
  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  # The repo is started once in test_helper.exs; the whole module is skipped
  # (:postgres excluded) when Postgres isn't available.
  @moduletag :postgres

  alias ExAgent.Message.Usage
  alias ExAgent.Server.Snapshot
  alias ExAgent.Store

  @repo ExAgent.TestRepo
  @store {ExAgent.Store.Postgres, @repo}

  defmodule ScanRepo do
    def query(sql, params, opts) do
      send(self(), :scan_query)

      with {:ok, result} <- ExAgent.TestRepo.query(sql, params, opts) do
        for [key, data] <- result.rows do
          send(self(), {:scan_row, key, if(is_binary(data), do: byte_size(data), else: 0)})
        end

        {:ok, result}
      end
    end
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

  test "a physical scan advances over foreign rows without transferring their payloads" do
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

               payload = String.duplicate("x", 131_072)

               foreign_keys =
                 for n <- 1..8 do
                   id = "foreign-#{n}"

                   :ok =
                     Store.save_agent_snapshot(
                       foreign,
                       Snapshot.new(agent_id: id, metadata: %{body: payload})
                     )

                   {:ok, encoded} = ExAgent.RuntimeIdentity.key(other, :agent, id)
                   "agent:" <> encoded
                 end

               {:ok, _} =
                 Store.transition(
                   writer,
                   :agent,
                   "own",
                   :absent,
                   ExAgent.Test.ContinuationFixtures.create("own")
                 )

               snapshot = %ExAgent.Session.Snapshot{
                 session_id: "session",
                 participants: [%{id: "h", kind: :human}],
                 status: :running,
                 current: "h",
                 policy_mod: "Example",
                 policy_state: %{}
               }

               # A same-namespace session snapshot row is scanned over, never a record.
               :ok = Store.save_session_snapshot(writer, snapshot)

               pages =
                 Stream.unfold(:first, fn
                   nil ->
                     nil

                   cursor ->
                     after_key = if cursor == :first, do: nil, else: cursor

                     {:ok, page} =
                       Store.scan_records(reader, %{
                         limit: 2,
                         after: after_key
                       })

                     %{rows: rows} =
                       @repo.query!(
                         "SELECT key, data FROM #{table} WHERE key > $1 ORDER BY key LIMIT $2",
                         [after_key || "", 2]
                       )

                     expected_cursor = if length(rows) == 2, do: hd(List.last(rows))
                     original = Enum.map(rows, fn [key, bytes] -> {key, bytes} end)

                     assert {:ok, ^page} =
                              ExAgent.Continuation.Storage.page(
                                original,
                                namespace,
                                expected_cursor
                              )

                     {page, page.cursor}
                 end)
                 |> Enum.take(6)

               assert List.last(pages).cursor == nil
               assert Enum.any?(pages, &(&1.records == [] and is_binary(&1.cursor)))
               keys = for page <- pages, record <- page.records, do: record["key"]
               assert keys == [[namespace, "agent", "own"]]

               foreign_bytes =
                 for key <- foreign_keys do
                   assert_receive {:scan_row, ^key, bytes}
                   bytes
                 end

               assert Enum.sum(foreign_bytes) == 0
               {:ok, own} = ExAgent.RuntimeIdentity.key(namespace, :agent, "own")

               @repo.query!("UPDATE #{table} SET data = $1 WHERE key = $2", [
                 "{broken",
                 "agent:" <> own
               ])

               assert {:error, :invalid_record} = Store.scan_records(reader)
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
