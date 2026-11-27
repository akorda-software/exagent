defmodule ExAgent.MigrationTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Migration, Store, TestRepo, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Message.Part.User
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.ContinuationFixtures, as: Fixture
  alias ExAgent.UsageLimits.Budget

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
    def up, do: ExAgent.Migration.up(version: 3, table: "Messages", memory_table: "Notes")
    def down, do: ExAgent.Migration.down(version: 0, table: "Messages", memory_table: "Notes")
  end

  defmodule BudgetLedger do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 2)
    def down, do: ExAgent.Migration.down(version: 1)
  end

  defmodule Timers do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 3)
    def down, do: ExAgent.Migration.down(version: 2)
  end

  defmodule LegacyTableName do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 3, table: "exagent_follow_ups")
  end

  defmodule FollowUpTableCollision do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 4, table: "exagent_follow_ups")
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
    assert Migration.migrated_version(repo: Repo, table: "Messages") == 3
    assert Migration.migrated_version(repo: Repo, table: "exagent_snapshots") == 3
    assert {:ok, 1} = Store.format_level({Store.Postgres, {Repo, table: "Messages"}})
    assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})

    for object <- ~w("Messages" "Notes" "Notes_version_seq" exagent_snapshots exagent_jobs
                     exagent_spend_budget_accounts exagent_spend_budget_reservations
                     exagent_quota_attempts exagent_quota_cooldowns exagent_tool_results) do
      assert %{rows: [[true]]} = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [object])
    end

    assert :ok = ExAgent.Jobs.Durable.check_schema(Repo)
    assert :ok = ExAgent.RateLimiter.Postgres.check_schema(Repo)
    assert :ok = Store.Postgres.check_recovery_schema({Repo, table: "Messages", segments: true})
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("Messages"))
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("exagent_snapshots"))
    assert :ok == Ecto.Migrator.down(Repo, 1, Custom, log: false)
    assert Migration.migrated_version(repo: Repo) == 0

    assert %{rows: [[nil, nil, nil]]} =
             Repo.query!(
               "SELECT to_regclass('exagent_snapshots'), to_regclass('exagent_jobs'), to_regclass('\"Notes_version_seq\"')"
             )
  end

  test "the generated upgrade enrolls the v2.3.0 Store and Memory schema and rolls back to 0" do
    # DDL from Store.Postgres.migrate/2 and Memory.Postgres.migrate/2 at v2.3.0.
    Repo.query!(~s"""
    CREATE TABLE "Messages" (
      key text PRIMARY KEY, data text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!(~s(CREATE SEQUENCE "Notes_version_seq"))

    Repo.query!(~s"""
    CREATE TABLE "Notes" (
      scope text PRIMARY KEY, version bigint NOT NULL, data text NOT NULL,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    snapshots = {Repo, table: "Messages"}
    memory = {Repo, table: "Notes"}
    snap = Snapshot.new(agent_id: "legacy", history: [], revision: 1)
    assert :ok = Store.Postgres.save_agent_snapshot(snapshots, snap)

    assert {:ok, memory_version} =
             ExAgent.Memory.Postgres.store(memory, "tenant", 0, %{"note" => "kept"})

    original = Repo.query!(~s(SELECT data, updated_at FROM "Messages")).rows
    upgrade = generate_legacy_upgrade!()
    assert Migration.migrated_version(repo: Repo) == 0
    assert :ok == Ecto.Migrator.up(Repo, 1, upgrade, log: false)

    assert Migration.migrated_version(repo: Repo, table: "Messages") ==
             Migration.current_version()

    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("Messages"))
    assert {:ok, 1} = Store.format_level({Store.Postgres, snapshots})
    assert :ok == Ecto.Migrator.down(Repo, 1, upgrade, log: false)
    assert Migration.migrated_version(repo: Repo) == 0

    assert %{rows: [[nil, nil]]} =
             Repo.query!("SELECT to_regclass('exagent_follow_ups'), to_regclass('exagent_jobs')")

    assert Repo.query!(~s(SELECT data, updated_at FROM "Messages")).rows == original
    assert {:ok, %Snapshot{revision: 1}} = Store.Postgres.load_agent_snapshot(snapshots, "legacy")

    assert {:ok, ^memory_version, %{"note" => "kept"}} =
             ExAgent.Memory.Postgres.load(memory, "tenant")
  end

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

  test "keeps a pinned v3 Store usable when it already uses the follow-up table name" do
    assert :ok == Ecto.Migrator.up(Repo, 1, LegacyTableName, log: false)
    store = Store.scoped({Store.Postgres, {Repo, table: "exagent_follow_ups"}}, "legacy")
    assert {:ok, %{items: []}} = ExAgent.Retention.inventory(store, id: "chat")
    assert {:ok, _} = ExAgent.Retention.erase(store, "chat", [])

    assert_raise ArgumentError, "ExAgent migration table names collide", fn ->
      Ecto.Migrator.up(Repo, 2, FollowUpTableCollision, log: false)
    end

    assert Migration.migrated_version(repo: Repo) == 3
  end

  for version <- [5, 6] do
    @version version
    test "enrolls legacy SQL #{@version} without rewriting data" do
      for version <- [1, 2, 4, 5, 6],
          version <= @version,
          sql <- Store.Postgres.migration_sql(:up, version: version),
          do: Repo.query!(sql)

      assert :ok = ExAgent.Memory.Postgres.migrate(Repo)
      assert {:ok, _} = ExAgent.Memory.Postgres.store(Repo, "tenant", 0, %{"note" => "kept"})
      snap = Snapshot.new(agent_id: "legacy", history: [], revision: 1)
      assert :ok = Store.Postgres.save_agent_snapshot(Repo, snap)

      before =
        Repo.query!("SELECT data, updated_at FROM exagent_snapshots WHERE key = 'agent:legacy'").rows

      assert {:ok, %{record: journal}} =
               Store.Postgres.transition(Repo, Fixture.key(), :absent, Fixture.create())

      assert Migration.migrated_version(repo: Repo) == 0
      target = Migration.current_version()
      assert %{status: :warning, details: %{pending_version: ^target}} = doctor("store.migration")
      assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
      assert Migration.migrated_version(repo: Repo) == 1
      assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})

      assert %{status: :warning, details: %{applied_version: 1, target_version: ^target}} =
               doctor("store.migration")

      assert :ok = Store.Postgres.check_recovery_schema(Repo)
      assert {:ok, ^journal} = Store.Postgres.load_record(Repo, Fixture.key())

      assert before ==
               Repo.query!(
                 "SELECT data, updated_at FROM exagent_snapshots WHERE key = 'agent:legacy'"
               ).rows

      assert :ok == Ecto.Migrator.down(Repo, 1, All, log: false)
      assert Migration.migrated_version(repo: Repo) == 0
      assert {:ok, %Snapshot{revision: 1}} = Store.Postgres.load_agent_snapshot(Repo, "legacy")
      assert {:ok, _, %{"note" => "kept"}} = ExAgent.Memory.Postgres.load(Repo, "tenant")
    end
  end

  test "v2 upgrades an attributed ledger from v1 and rolls back without losing receipts" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)

    ledger =
      Budget.Postgres.new(Repo, scope: "v1 ledger", limit_cents: 100, window_ms: 86_400_000)

    row =
      Repo.query!(
        """
        INSERT INTO exagent_spend_budget_accounts (scope, limit_microcents, window_ms)
        VALUES ($1, $2, $3)
        """,
        [ledger.scope, 100_000_000, 86_400_000]
      )

    assert row.num_rows == 1

    assert %{num_rows: 1} =
             Repo.query!(
               """
               INSERT INTO exagent_spend_budget_reservations
                 (scope, id, request_id, reserved_at, window_start, held_microcents)
               VALUES ($1, 'v1', 'old-request', 1, 0, 1000000)
               """,
               [ledger.scope]
             )

    target = Migration.current_version()

    assert %{status: :warning, details: %{applied_version: 1, pending_version: ^target}} =
             doctor("store.migration")

    assert :ok == Ecto.Migrator.up(Repo, 2, BudgetLedger, log: false)

    assert %{status: :warning, details: %{applied_version: 2, target_version: ^target}} =
             doctor("store.migration")

    assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})

    assert {:ok, %{items: [%{id: "v1", held_cents: 1, charged_cents: nil, labels: %{}}]}} =
             Budget.Postgres.statement(ledger, [])

    request = %{
      id: "v2",
      request_id: "new-request",
      amount: 1_000_000,
      labels: %{"kind" => "model"}
    }

    assert :ok = Budget.Postgres.reserve(ledger, request, 5_000)
    assert :ok = Budget.Postgres.settle(ledger, "v1", {:priced, 500_000}, 5_000)
    assert :ok == Ecto.Migrator.down(Repo, 2, BudgetLedger, log: false)
    assert Migration.migrated_version(repo: Repo) == 1

    assert %{status: :warning, details: %{budget_writer_required_version: 2}, action: action} =
             doctor("store.migration")

    assert action =~ "Budget"

    assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
             Budget.Postgres.reserve(ledger, %{request | id: "v1-writer"}, 5_000)

    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('exagent_spend_budget_thresholds')")

    assert %{rows: [["v1", 500_000], ["v2", nil]]} =
             Repo.query!(
               "SELECT id, charged_microcents FROM exagent_spend_budget_reservations ORDER BY id"
             )

    assert %{rows: [[false]]} =
             Repo.query!("""
             SELECT EXISTS (
               SELECT 1 FROM pg_attribute
               WHERE attrelid = 'exagent_spend_budget_reservations'::regclass
                 AND attname = 'labels' AND NOT attisdropped
             )
             """)
  end

  test "v3 installs and rolls back the timer index over a populated v2 schema" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
    assert :ok == Ecto.Migrator.up(Repo, 2, BudgetLedger, log: false)
    assert Migration.migrated_version(repo: Repo) == 2

    target = Migration.current_version()

    assert %{status: :warning, details: %{applied_version: 2, pending_version: ^target}} =
             doctor("store.migration")

    ledger = Budget.Postgres.new(Repo, scope: "v2", limit_cents: 100, window_ms: 86_400_000)
    labels = %{"kind" => "model"}
    request = %{id: "held", request_id: "request", amount: 1_000_000, labels: labels}
    assert :ok = Budget.Postgres.reserve(ledger, request, 5_000)

    assert {:ok, %{items: [%{labels: ^labels}]} = statement} =
             Budget.Postgres.statement(ledger, [])

    assert {:ok, %{record: record}} =
             Store.Postgres.transition(Repo, Fixture.key(), :absent, Fixture.create())

    index = fn -> Store.Postgres.Recovery.check_timer_schema(Repo, ~s("exagent_snapshots")) end
    assert {:error, {:store_migration_required, 7}} = index.()
    assert :ok == Ecto.Migrator.up(Repo, 3, Timers, log: false)
    assert Migration.migrated_version(repo: Repo) == 3
    assert :ok = index.()

    assert %{status: :warning, details: %{applied_version: 3, target_version: ^target}} =
             doctor("store.migration")

    assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})
    assert {:ok, ^record} = Store.Postgres.load_record(Repo, Fixture.key())
    assert {:ok, ^statement} = Budget.Postgres.statement(ledger, [])

    assert :ok == Ecto.Migrator.down(Repo, 3, Timers, log: false)
    assert Migration.migrated_version(repo: Repo) == 2
    assert {:error, {:store_migration_required, 7}} = index.()
    assert :ok = Store.Postgres.check_recovery_schema(Repo)
    assert {:ok, ^record} = Store.Postgres.load_record(Repo, Fixture.key())
    assert {:ok, ^statement} = Budget.Postgres.statement(ledger, [])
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

  test "v3 rollback refuses an open timer and succeeds after the host settles it" do
    assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
    assert :ok == Ecto.Migrator.up(Repo, 2, BudgetLedger, log: false)
    assert :ok == Ecto.Migrator.up(Repo, 3, Timers, log: false)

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
                          unified_version: 3
                        }
                      } = doctor("store.recovery")

               assert action =~ "unified ExAgent migration 3"
               assert action =~ "Store SQL 7"
               Repo.rollback(:restore_index)
             end)

    assert_raise ArgumentError, ~r/open timers.*exagent_snapshots/, fn ->
      Ecto.Migrator.down(Repo, 3, Timers, log: false)
    end

    assert Migration.migrated_version(repo: Repo) == 3
    assert :ok = Store.Postgres.Recovery.check_timer_schema(Repo, ~s("exagent_snapshots"))

    assert {:ok, %{continuation: ready}} =
             Continuation.supply_result(store, timer, {:not_executed, "Closed"},
               tool: tool,
               actor: :host,
               authorize: fn :host, :supply_result, _ -> {:ok, "host"} end
             )

    assert {:ok, %{output: "Done"}} = ExAgent.resume(agent, ready, continuation: config)
    assert :ok == Ecto.Migrator.down(Repo, 3, Timers, log: false)
    assert Migration.migrated_version(repo: Repo) == 2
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

  defp doctor(id) do
    ExAgent.Mix.Doctor.report(:exagent,
      store: {Store.Postgres, Repo},
      check_store: true,
      check_recovery: true,
      model: "test"
    ).checks
    |> Enum.find(&(&1.id == id))
  end
end
