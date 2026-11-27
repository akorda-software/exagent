defmodule ExAgent.MigrationTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Migration, Store, TestRepo}
  alias ExAgent.Message.Part.User
  alias ExAgent.Message.Usage
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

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
                     exagent_quota_attempts exagent_quota_cooldowns exagent_tool_results) do
      assert %{rows: [[true]]} = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [object])
    end

    assert :ok = ExAgent.Jobs.Durable.check_schema(Repo)
    assert :ok = ExAgent.RateLimiter.Postgres.check_schema(Repo)
    assert :ok = Store.Postgres.check_recovery_schema({Repo, table: "Messages", segments: true})
    assert :ok == Ecto.Migrator.down(Repo, 1, Custom, log: false)
    assert Migration.migrated_version(repo: Repo) == 0

    assert %{rows: [[nil, nil, nil]]} =
             Repo.query!(
               "SELECT to_regclass('exagent_snapshots'), to_regclass('exagent_jobs'), to_regclass('\"Notes_version_seq\"')"
             )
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
      assert %{status: :warning, details: %{pending_version: 1}} = doctor("store.migration")
      assert :ok == Ecto.Migrator.up(Repo, 1, All, log: false)
      assert Migration.migrated_version(repo: Repo) == 1
      assert {:ok, 1} = Store.format_level({Store.Postgres, Repo})

      assert %{status: :ok, details: %{applied_version: 1, target_version: 1}} =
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
      model: "test"
    ).checks
    |> Enum.find(&(&1.id == id))
  end
end
