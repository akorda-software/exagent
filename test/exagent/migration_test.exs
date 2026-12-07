defmodule ExAgent.MigrationTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Migration, Store, TestRepo, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Message.Part.User
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot
  alias ExAgent.Store.Postgres.{Maintenance, Retention}

  @moduletag :postgres

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule All do
    use Ecto.Migration

    def up do
      ExAgent.Migration.up(version: 1)
      ExAgent.Migration.up(version: 1)
    end

    def down do
      ExAgent.Migration.down(version: 0)
      ExAgent.Migration.down(version: 0)
    end
  end

  defmodule Custom do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 1, table: "Messages", memory_table: "Notes")
    def down, do: ExAgent.Migration.down(version: 0, table: "Messages", memory_table: "Notes")
  end

  defmodule LegacyStore do
    use Ecto.Migration
    def up, do: :ok = ExAgent.Store.Postgres.migrate(repo())
  end

  setup do
    schema = "exagent_upgrade_#{System.unique_integer([:positive])}"
    TestRepo.query!("CREATE SCHEMA #{schema}")
    on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

    opts =
      Keyword.take(TestRepo.config(), [
        :hostname,
        :socket_dir,
        :port,
        :database,
        :username,
        :password
      ])

    start_supervised!({Repo, opts ++ [log: false, parameters: [search_path: schema]]})
    :ok
  end

  test "one fresh migration installs all tables and rolls back only empty owned objects" do
    assert Migration.migrated_version(repo: Repo) == 0
    assert :ok == Ecto.Migrator.up(Repo, 1, Custom, log: false)
    assert Migration.migrated_version(repo: Repo, table: "Messages") == 1
    assert Migration.migrated_version(repo: Repo, table: "exagent_snapshots") == 1
    assert {:ok, 1} = Store.format_level({Store.Postgres, {Repo, table: "Messages"}})
    assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})

    for object <- ~w("Messages" "Notes" "Notes_version_seq" exagent_snapshots exagent_jobs
                     exagent_spend_budget_accounts exagent_spend_budget_reservations
                     exagent_spend_budget_thresholds exagent_quota_attempts exagent_quota_cooldowns
                     exagent_tool_results exagent_follow_ups exagent_follow_ups_subject
                     exagent_follow_ups_due) do
      assert %{rows: [[true]]} = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [object])
    end

    assert :ok = ExAgent.Jobs.Durable.check_schema(Repo)
    assert :ok = ExAgent.RateLimiter.Postgres.check_schema(Repo)
    assert :ok = Store.Postgres.check_recovery_schema({Repo, table: "Messages", segments: true})
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("Messages"))
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("exagent_snapshots"))
    assert :ok = Store.Postgres.check_retention_schema({Repo, table: "Messages"})
    assert :ok = Store.Postgres.check_retention_schema(Repo)
    assert %{rows: []} = Repo.query!("SELECT labels FROM exagent_spend_budget_reservations")
    assert :ok == Ecto.Migrator.down(Repo, 1, Custom, log: false)
    assert Migration.migrated_version(repo: Repo) == 0

    assert %{rows: []} =
             Repo.query!("""
             SELECT relname FROM pg_class WHERE relnamespace = current_schema()::regnamespace
             AND relname NOT IN ('schema_migrations', 'schema_migrations_pkey')
             """)

    assert %{rows: []} =
             Repo.query!(
               "SELECT proname FROM pg_proc WHERE pronamespace = current_schema()::regnamespace"
             )
  end

  test "enrollment and rollback preserve the published 2.2.x Store data" do
    # The original Store.Postgres.migrate/1 DDL is identical in v2.2.0–v2.2.4.
    create_legacy_store!("exagent_snapshots")
    original = insert_legacy_snapshot!("exagent_snapshots")

    assert Migration.migrated_version(repo: Repo) == 0
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
    assert Migration.migrated_version(repo: Repo) == 1
    assert :ok = Store.Postgres.check_recovery_schema(Repo)

    assert {:ok, %Snapshot{revision: 2}} =
             Store.Postgres.load_agent_snapshot(Repo, "published-chat")

    assert :ok == Ecto.Migrator.down(Repo, 1, All, log: false)
    assert Migration.migrated_version(repo: Repo) == 0
    assert Repo.query!("SELECT data, updated_at FROM exagent_snapshots").rows == [original]

    assert {:ok, %Snapshot{revision: 2}} =
             Store.Postgres.load_agent_snapshot(Repo, "published-chat")

    assert {:error, {:store_migration_required, 7}} =
             Store.Postgres.Recovery.check_timer_schema(Repo, "exagent_snapshots")

    assert {:error, :retention_migration_required} = Store.Postgres.check_retention_schema(Repo)
  end

  test "a 2.x host can replay Store.Postgres.migrate/1 and then enroll in unified v1" do
    assert :ok == Ecto.Migrator.up(Repo, 1, LegacyStore, log: false)

    assert %{status: :warning, details: %{applied_version: 0, pending_version: 2}} =
             doctor("store.migration")

    assert %{
             status: :missing,
             details: %{reason: :store_migration_required, version: 7, unified_version: 1}
           } = doctor("store.postgres")

    assert :ok == Ecto.Migrator.up(Repo, 2, All, log: false)

    assert %{status: :warning, details: %{applied_version: 1, target_version: 2}} =
             doctor("store.migration")

    assert %{status: :ok} = doctor("store.postgres")

    assert :ok == Ecto.Migrator.down(Repo, 2, All, log: false)
    assert Migration.migrated_version(repo: Repo) == 0
  end

  test "the generated upgrade enrolls the 2.3.0 Store, Memory and C7 journals and rolls back to 0" do
    create_legacy_store!("Messages")

    # DDL from Memory.Postgres.migrate/2 at v2.3.0.
    Repo.query!(~s(CREATE SEQUENCE "Notes_version_seq"))

    Repo.query!(~s"""
    CREATE TABLE "Notes" (
      scope text PRIMARY KEY, version bigint NOT NULL, data text NOT NULL,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    snapshots = {Repo, table: "Messages"}
    store = Store.scoped({Store.Postgres, snapshots}, "published")
    memory = {Repo, table: "Notes"}
    insert_legacy_snapshot!("Messages")

    assert {:ok, {:agent, encoded}} =
             ExAgent.Continuation.Record.key({"published", :agent, "agent"})

    journal = legacy_fixture!("agent.json")

    Repo.query!(~s|INSERT INTO "Messages" (key, data) VALUES ($1, $2)|, [
      "agent:" <> encoded,
      journal
    ])

    [[memory_version]] =
      Repo.query!(
        ~s|INSERT INTO "Notes" (scope, version, data) VALUES ($1, nextval('"Notes_version_seq"'), $2) RETURNING version|,
        ["tenant", ~s({"note":"kept"})]
      ).rows

    original = Repo.query!(~s(SELECT data, updated_at FROM "Messages" ORDER BY key)).rows
    upgrade = generate_legacy_upgrade!()
    assert Migration.migrated_version(repo: Repo) == 0
    assert :ok == Ecto.Migrator.up(Repo, 1, upgrade, log: false)
    assert Migration.migrated_version(repo: Repo, table: "Messages") == 2

    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("Messages"))
    assert :ok = Store.Postgres.check_retention_schema(snapshots)
    assert {:ok, 1} = Store.format_level({Store.Postgres, snapshots})
    assert {:ok, %{status: :pending}} = Continuation.get(store, "agent")
    assert {:error, :run_header_missing} = Continuation.list_runs(store)
    assert {:error, :run_header_missing} = Continuation.census(store)

    assert {:error, {:run_header_missing, %{namespace: "published", id: "agent"}}} =
             Store.Postgres.verify_run_headers(snapshots)

    assert :ok = Store.Postgres.rebuild_run_headers(snapshots)
    assert :ok = Store.Postgres.verify_run_headers(snapshots)
    assert {:ok, %{items: [%{id: "agent", status: :pending}]}} = Continuation.list_runs(store)
    assert {:ok, %{open: 1, unclassified: 0, groups: [%{count: 1}]}} = Continuation.census(store)
    assert :ok == Ecto.Migrator.down(Repo, 1, upgrade, log: false)
    assert Migration.migrated_version(repo: Repo) == 0

    assert %{rows: [[nil, nil, nil]]} =
             Repo.query!(
               "SELECT to_regclass('exagent_follow_ups'), to_regclass('exagent_jobs'), to_regclass('exagent_snapshots')"
             )

    assert Repo.query!(~s(SELECT data, updated_at FROM "Messages" ORDER BY key)).rows == original

    assert {:ok, %Snapshot{revision: 2}} =
             Store.Postgres.load_agent_snapshot(snapshots, "published-chat")

    assert {:ok, ^memory_version, %{"note" => "kept"}} =
             ExAgent.Memory.Postgres.load(memory, "tenant")
  end

  test "maintenance backs off, reports a missing index per table and resets after a deletion" do
    assert :ok == Ecto.Migrator.up(Repo, 1, Custom, log: false)

    opts = [repo: Repo, table: "Messages", interval_ms: 10_000, max_interval_ms: 25_000]

    assert %{id: Maintenance, start: {Maintenance, :start_link, [^opts]}} =
             Supervisor.child_spec({Maintenance, opts}, [])

    server = start_supervised!({Maintenance, opts})
    assert :sys.get_state(server).delay == 10_000

    event = [:exagent, :store, :postgres, :maintenance_failed]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, event, &__MODULE__.observe_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert %{status: :ok} = doctor("store.maintenance", {Repo, table: "Messages"})

    for table <- ["Messages", "exagent_snapshots"] do
      send(server, :purge)
      assert :sys.get_state(server).delay == 20_000
      refute_received {^event, _, _}

      quoted = ~s("#{table}")
      [_drop_expiry, drop_forks] = Retention.migration_sql(:down, quoted)
      Repo.query!(drop_forks)

      assert %{
               status: :missing,
               details: %{
                 failures: [%{table: ^table, error: %{type: "retention_migration_required"}}]
               }
             } = doctor("store.maintenance", {Repo, table: "Messages"})

      key = "retention_subject:" <> String.duplicate("f", 64)
      marker = "sealed_until:" <> String.duplicate("a", 22) <> ":1"
      Repo.query!("INSERT INTO #{quoted} (key, data) VALUES ($1, $2)", [key, marker])

      send(server, :purge)
      assert :sys.get_state(server).delay == 25_000

      assert_received {^event, %{count: 1},
                       %{
                         repo: Repo,
                         table: ^table,
                         error: %{type: "retention_migration_required"}
                       }}

      refute_received {^event, _, _}

      assert %{rows: [[^marker]]} =
               Repo.query!("SELECT data FROM #{quoted} WHERE key = $1", [key])

      for sql <- Retention.migration_sql(:up, quoted), do: Repo.query!(sql)
      send(server, :purge)
      assert :sys.get_state(server).delay == 10_000
      assert %{rows: []} = Repo.query!("SELECT data FROM #{quoted} WHERE key = $1", [key])
    end
  end

  test "a retention page advances across live links to reach an orphan" do
    Repo.query!(~s"""
    CREATE TABLE exagent_snapshots (
      key text COLLATE "en-x-icu" PRIMARY KEY, data text COLLATE "en-x-icu" NOT NULL,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)

    ns_key = fn suffix -> "retention_subject:" <> String.duplicate(suffix, 64) end
    generation = String.duplicate("g", 22)
    live = ns_key.("1")
    orphan = ns_key.("2")
    root = ns_key.("3")

    data = "forks:" <> Jason.encode!(["open", "family", generation, []])
    data_prefix = "fork:"

    Repo.query!("INSERT INTO exagent_snapshots (key, data) VALUES ($1, $2), ($3, $4), ($5, $6)", [
      root,
      data,
      live,
      data_prefix <> String.duplicate("3", 64) <> ":" <> generation,
      orphan,
      data_prefix <> String.duplicate("4", 64) <> ":" <> generation
    ])

    assert {:ok, {0, ^live}} = Store.Postgres.purge_expired_retention(Repo, 1, "")
    assert {:ok, {1, ^orphan}} = Store.Postgres.purge_expired_retention(Repo, 1, live)
    assert {:ok, {0, ""}} = Store.Postgres.purge_expired_retention(Repo, 1, orphan)

    assert %{rows: [[^live], [^root]]} =
             Repo.query!(
               ~s|SELECT key FROM exagent_snapshots WHERE key LIKE 'retention%' ORDER BY key COLLATE "C"|
             )
  end

  def observe_event(event, measurements, meta, observer),
    do: send(observer, {event, measurements, meta})

  defp create_legacy_store!(table) do
    # DDL from Store.Postgres.migrate/2 at v2.2.x and v2.3.0.
    Repo.query!(~s"""
    CREATE TABLE "#{table}" (
      key text PRIMARY KEY, data text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)
  end

  defp insert_legacy_snapshot!(table) do
    Repo.query!(
      ~s|INSERT INTO "#{table}" (key, data) VALUES ($1, $2) RETURNING data, updated_at|,
      ["agent:published-chat", legacy_fixture!("server_snapshot.json")]
    ).rows
    |> List.first()
  end

  defp legacy_fixture!(name),
    do: File.read!(Path.expand("../fixtures/published-2.3.0/#{name}", __DIR__))

  defp generate_legacy_upgrade! do
    files = %{
      "lib/legacy_host/repo.ex" => """
      defmodule LegacyHost.Repo do
        use Ecto.Repo, otp_app: :legacy_host, adapter: Ecto.Adapters.Postgres
      end
      """,
      "priv/repo/migrations/20261127000001_install_exagent.exs" => """
      defmodule LegacyHost.Repo.Migrations.InstallExagent do
        use Ecto.Migration

        def up do
          :ok = ExAgent.Store.Postgres.migrate(repo(), "Messages")
          :ok = ExAgent.Memory.Postgres.migrate(repo(), "Notes")
        end
      end
      """
    }

    project = Igniter.Test.test_project(app_name: :legacy_host, files: files)

    upgraded =
      Enum.reduce(Map.keys(files), project, fn path, acc ->
        Igniter.include_existing_file(acc, path)
      end)
      |> Igniter.compose_task("exagent.upgrade", ~w(--table Messages --memory-table Notes))
      |> Igniter.Test.apply_igniter!()

    [{path, source}] =
      Map.to_list(Map.drop(upgraded.assigns.test_files, Map.keys(project.assigns.test_files)))

    [{migration, _beam}] = Code.compile_string(source, path)
    migration
  end

  test "unified v1 refuses a preexisting follow-up relation without changing the schema" do
    Repo.query!("CREATE TABLE exagent_follow_ups (owned_by_host boolean)")
    Repo.query!("INSERT INTO exagent_follow_ups VALUES (true)")

    assert_raise ArgumentError, "the scheduled follow-up table name is already in use", fn ->
      Ecto.Migrator.up(Repo, 1, All, log: false)
    end

    assert Migration.migrated_version(repo: Repo) == 0
    assert %{rows: [[true]]} = Repo.query!("SELECT owned_by_host FROM exagent_follow_ups")
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('exagent_snapshots')")
  end

  test "unified v1 cannot be mistaken for the incomplete development version" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)

    Repo.query!("""
    UPDATE exagent_schema_migrations SET created_objects = array_remove(created_objects, 'exagent_follow_ups')
    """)

    assert_raise ArgumentError, ~r/recreate the unified schema/, fn ->
      Migration.migrated_version(repo: Repo)
    end
  end

  test "a fresh table writes segments and service tiers at the 3.0 level" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
    config = {Repo, segments: true}
    store = {Store.Postgres, config}
    assert {:ok, 1} = Store.format_level(store)
    assert %{status: :ok, details: %{write_level: 1, reader_level: 1}} = doctor("store.format")

    snap =
      Snapshot.new(
        agent_id: "segment-probe",
        history: [ExAgent.Message.new_request([%User{content: String.duplicate("text", 2048)}])],
        revision: 1
      )

    assert :ok = Store.Postgres.save_agent_snapshot(config, snap)

    assert %{rows: [[[_ | _]]]} =
             Repo.query!(
               "SELECT segment_refs FROM exagent_snapshots WHERE key = 'agent:segment-probe'"
             )

    for descriptor <- [Repo, config] do
      assert {:ok, %Snapshot{revision: 1}} =
               Store.Postgres.load_agent_snapshot(descriptor, snap.agent_id)
    end

    usage = Usage.with_service_tier(%Usage{input_tokens: 10, output_tokens: 5}, "flex")
    tier_snapshot = Snapshot.new(agent_id: "tier-probe", usage: usage)

    for descriptor <- [Repo, config] do
      assert :ok = Store.Postgres.save_agent_snapshot(descriptor, tier_snapshot)

      assert {:ok, ^tier_snapshot} =
               Store.Postgres.load_agent_snapshot(descriptor, tier_snapshot.agent_id)
    end
  end

  test "rollback refuses an open timer and succeeds after the host settles it" do
    assert :ok == Ecto.Migrator.up(Repo, 1, LegacyStore, log: false)
    assert :ok == Ecto.Migrator.up(Repo, 2, All, log: false)

    store = Store.scoped({Store.Postgres, Repo}, "tenant")
    wake_at = System.system_time(:millisecond) + 60_000

    tool =
      Tool.new(
        name: "wait",
        requires_deferral: true,
        call: fn _, _ -> {:defer, %{}, kind: :timer, wake_at: wake_at} end
      )

    calls = [%ToolCall{tool_name: "wait", tool_call_id: "timer", args: %{}}]
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}, "Done"]}, tools: [tool])
    reference = %{"id" => "timer", "version" => "1"}

    config = %{
      store: store,
      id: "timer",
      durability: :durable,
      definition: reference,
      policy: reference,
      model_ref: reference,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      },
      expires_at: nil,
      lease_ms: 60_000
    }

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "Wait", continuation: config)
    assert {:ok, [timer]} = Continuation.pending(store, config.id)

    assert {:error, :restore_index} =
             Repo.transaction(fn ->
               for sql <- Store.Postgres.migration_sql(:down, version: 7), do: Repo.query!(sql)

               assert %{
                        status: :missing,
                        action: action,
                        details: %{
                          reason: :store_migration_required,
                          version: 7,
                          unified_version: 1
                        }
                      } = doctor("store.recovery")

               assert action =~ "unified ExAgent migration 1"
               assert action =~ "Store SQL 7"
               Repo.rollback(:restore_index)
             end)

    assert_raise ArgumentError, ~r/open timers.*exagent_snapshots/, fn ->
      Ecto.Migrator.down(Repo, 2, All, log: false)
    end

    assert Migration.migrated_version(repo: Repo) == 1
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("exagent_snapshots"))

    assert {:ok, %{continuation: ready}} =
             Continuation.supply_result(store, timer, {:not_executed, "Closed"},
               tool: tool,
               actor: :host,
               authorize: fn :host, :supply_result, _ -> {:ok, "host"} end
             )

    assert {:ok, %{output: "Done"}} = ExAgent.resume(agent, ready, continuation: config)
    assert :ok == Ecto.Migrator.down(Repo, 2, All, log: false)
    assert Migration.migrated_version(repo: Repo) == 0
  end

  test "a future format finalization is atomic and keeps an audit receipt" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
    store = {Store.Postgres, Repo}

    assert_raise ArgumentError, ~r/next level supported/, fn ->
      Store.finalize_format(store, from: 1, to: 2, actor: "deploy")
    end

    assert {:ok, 1} = Store.format_level(store)

    # A future release would validate the change at the public Store boundary.
    attempts =
      for actor <- ["deploy-a", "deploy-b"] do
        Task.async(fn ->
          Store.Postgres.finalize_format(Repo, %{from: 1, to: 2, actor: actor})
        end)
      end

    {wins, losses} = Enum.split_with(Task.await_many(attempts), &match?({:ok, _}, &1))
    assert [{:ok, %{from: 1, to: 2, actor: actor, at: at}}] = wins
    assert [{:error, {:format_level_conflict, 2}}] = losses

    assert %{rows: [[audit]]} =
             Repo.query!("SELECT data FROM exagent_snapshots WHERE key = 'format:audit:2'")

    assert Jason.decode!(audit) == %{"from" => 1, "to" => 2, "actor" => actor, "at" => at}
    assert {:error, {:unsupported_store_format, :store, 2, 1}} = Store.format_level(store)

    assert %{status: :missing, details: %{write_level: 2, reader_level: 1}} =
             doctor("store.format")

    assert_raise RuntimeError, ~r/store_format_finalized/, fn ->
      Ecto.Migrator.down(Repo, 1, All, log: false)
    end

    assert Migration.migrated_version(repo: Repo) == 1
  end

  defmodule CollisionTableFresh do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 0, table: "exagent_actor_checkpoints")
  end

  defmodule CollisionMemoryFresh do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(memory_table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 0, memory_table: "exagent_actor_checkpoints")
  end

  defmodule CollisionBothFresh do
    use Ecto.Migration

    def up,
      do:
        ExAgent.Migration.up(
          table: "exagent_actor_checkpoints",
          memory_table: "exagent_actor_checkpoints_2"
        )

    def down,
      do:
        ExAgent.Migration.down(
          version: 0,
          table: "exagent_actor_checkpoints",
          memory_table: "exagent_actor_checkpoints_2"
        )
  end

  defmodule CollisionTableV1 do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 1, table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 0, table: "exagent_actor_checkpoints")
  end

  defmodule CollisionTableV2 do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 2, table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 1, table: "exagent_actor_checkpoints")
  end

  defmodule CollisionMemoryV1 do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 1, memory_table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 0, memory_table: "exagent_actor_checkpoints")
  end

  defmodule CollisionMemoryV2 do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 2, memory_table: "exagent_actor_checkpoints")
    def down, do: ExAgent.Migration.down(version: 1, memory_table: "exagent_actor_checkpoints")
  end

  test "fresh default migration resolves actor checkpoints cleanly when table or memory_table uses its default name" do
    alias ExAgent.Coordination.Actors.CheckpointStore

    for {mod, expected_cp_table, store_config} <- [
          {CollisionTableFresh, "exagent_actor_checkpoints_2",
           {Repo, table: "exagent_actor_checkpoints"}},
          {CollisionMemoryFresh, "exagent_actor_checkpoints_2", Repo},
          {CollisionBothFresh, "exagent_actor_checkpoints_3",
           {Repo, table: "exagent_actor_checkpoints"}}
        ] do
      assert :ok == Ecto.Migrator.up(Repo, 10, mod, log: false)
      assert Migration.migrated_version(repo: Repo) == 2

      assert %{rows: [[true]]} =
               Repo.query!("SELECT to_regclass($1) IS NOT NULL", [expected_cp_table])

      cp_store = CheckpointStore.store({Store.Postgres, store_config})
      assert :ok = cp_store.save.({nil, :actor}, %{version: 1, data: :saved, calendar: []})
      assert {:ok, %{data: :saved}} = cp_store.load.({nil, :actor})

      assert_raise ArgumentError, ~r/holds data/, fn ->
        Ecto.Migrator.down(Repo, 10, mod, log: false)
      end

      Repo.query!("DELETE FROM #{expected_cp_table}")
      assert :ok == Ecto.Migrator.down(Repo, 10, mod, log: false)
      assert Migration.migrated_version(repo: Repo) == 0

      assert %{rows: [[false]]} =
               Repo.query!("SELECT to_regclass($1) IS NOT NULL", [expected_cp_table])
    end
  end

  test "v1 databases with data in table or memory_table named exagent_actor_checkpoints upgrade to v2 and roll back cleanly" do
    alias ExAgent.Coordination.Actors.CheckpointStore

    # Case 1: snapshots table named exagent_actor_checkpoints with existing v1 snapshot
    assert :ok == Ecto.Migrator.up(Repo, 1, CollisionTableV1, log: false)
    store = {Store.Postgres, {Repo, table: "exagent_actor_checkpoints"}}
    snapshot = Snapshot.new(agent_id: "chat-1", revision: 1)
    assert :ok = Store.save_agent_snapshot(store, snapshot)

    cp_store = CheckpointStore.store(store)
    assert {:error, {:unified_migration_required, 2}} = cp_store.load.({nil, :a1})

    assert :ok == Ecto.Migrator.up(Repo, 2, CollisionTableV2, log: false)
    assert Migration.migrated_version(repo: Repo, table: "exagent_actor_checkpoints") == 2
    assert {:ok, %Snapshot{revision: 1}} = Store.load_agent_snapshot(store, "chat-1")
    assert :ok = cp_store.save.({nil, :a1}, %{version: 1, data: :ok_table, calendar: []})
    assert {:ok, %{data: :ok_table}} = cp_store.load.({nil, :a1})

    assert_raise ArgumentError, ~r/holds data/, fn ->
      Ecto.Migrator.down(Repo, 2, CollisionTableV2, log: false)
    end

    Repo.query!("DELETE FROM exagent_actor_checkpoints_2")
    assert :ok == Ecto.Migrator.down(Repo, 2, CollisionTableV2, log: false)
    assert Migration.migrated_version(repo: Repo, table: "exagent_actor_checkpoints") == 1
    assert {:ok, %Snapshot{revision: 1}} = Store.load_agent_snapshot(store, "chat-1")
    assert {:error, {:unified_migration_required, 2}} = cp_store.load.({nil, :a1})

    # Clean up Case 1 before running Case 2 in the same test schema
    Repo.query!("DELETE FROM exagent_actor_checkpoints WHERE key <> 'format:level'")
    assert :ok == Ecto.Migrator.down(Repo, 1, CollisionTableV1, log: false)

    # Case 2: memory_table named exagent_actor_checkpoints with existing v1 memory entry
    assert :ok == Ecto.Migrator.up(Repo, 1, CollisionMemoryV1, log: false)
    mem_store = {ExAgent.Memory.Postgres, {Repo, table: "exagent_actor_checkpoints"}}

    assert {:ok, %{"/memories/notes.md" => "v1-data"}} =
             ExAgent.Memory.update(mem_store, "scope-1", fn _ ->
               {:ok, %{"/memories/notes.md" => "v1-data"}}
             end)

    cp_store_mem = CheckpointStore.store({Store.Postgres, Repo})
    assert {:error, {:unified_migration_required, 2}} = cp_store_mem.load.({nil, :a2})

    assert :ok == Ecto.Migrator.up(Repo, 2, CollisionMemoryV2, log: false)
    assert Migration.migrated_version(repo: Repo) == 2

    assert {:ok, %{"/memories/notes.md" => "v1-data"}} =
             ExAgent.Memory.files(mem_store, "scope-1")

    assert :ok = cp_store_mem.save.({nil, :a2}, %{version: 1, data: :ok_mem, calendar: []})
    assert {:ok, %{data: :ok_mem}} = cp_store_mem.load.({nil, :a2})

    Repo.query!("DELETE FROM exagent_actor_checkpoints_2")
    assert :ok == Ecto.Migrator.down(Repo, 2, CollisionMemoryV2, log: false)
    assert Migration.migrated_version(repo: Repo) == 1

    assert {:ok, %{"/memories/notes.md" => "v1-data"}} =
             ExAgent.Memory.files(mem_store, "scope-1")

    assert {:error, {:unified_migration_required, 2}} = cp_store_mem.load.({nil, :a2})
  end

  defp doctor(id, config \\ Repo) do
    ExAgent.Mix.Doctor.report(:exagent,
      store: {Store.Postgres, config},
      check_store: true,
      check_recovery: true,
      model: "test"
    ).checks
    |> Enum.find(&(&1.id == id))
  end
end
