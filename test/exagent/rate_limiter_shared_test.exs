defmodule ExAgent.RateLimiterSharedTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Message, RateLimiter, RequestError, Run, RunError, Store}
  alias ExAgent.Continuation.{JobAdmission, Record}
  alias ExAgent.Coordination.Flow
  alias ExAgent.Message.Usage
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.RateLimiter.Postgres
  alias ExAgent.Test.NamedModel

  @repo ExAgent.TestRepo
  @budget 5_000
  @migration_required {:rate_limiter_migration_required, 1}

  defmodule ReplicaRepo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Probe do
    @behaviour ExAgent.RateLimiter.Adapter

    @impl true
    def acquire(%{owner: owner} = probe, request, timeout) do
      reply =
        if probe[:backend],
          do: Postgres.acquire(probe.backend, request, timeout),
          else: Map.get(probe[:replies] || %{}, request.key, Map.get(probe, :reply, :ok))

      send(owner, {:quota_acquire, self(), request, timeout, reply})
      if probe[:hold] == :acquire or probe[:hold_key] == request.key, do: wait()
      reply
    end

    @impl true
    def settle(%{owner: owner} = probe, key, id, outcome, timeout) do
      send(owner, {:quota_settle, self(), key, id, outcome})

      if probe[:first_settlement] && :atomics.exchange(probe.first_settlement, 1, 1) == 0,
        do: wait()

      if settle = probe[:settle], do: settle.(key, id, outcome, timeout), else: :ok
    end

    @impl true
    def reset_cooldown(_probe, _key, _timeout), do: :ok

    defp wait do
      receive do
        :ack -> :ok
      end
    end
  end

  defmodule InsertBarrierRepo do
    defdelegate in_transaction?(), to: ExAgent.TestRepo
    defdelegate transact(fun, opts), to: ExAgent.TestRepo

    def query(sql, params, opts) do
      owner = Process.get(__MODULE__)
      send(owner, {:quota_statement, self(), sql})
      result = ExAgent.TestRepo.query(sql, params, opts)

      if String.contains?(sql, "INSERT INTO exagent_quota_attempts") do
        send(owner, {:before_commit, self()})

        receive do
          :commit -> result
        end
      else
        result
      end
    end
  end

  defmodule MissingQuotaRepo do
    def in_transaction?, do: false
    def transact(fun, _opts), do: fun.()

    def query("SELECT current_setting" <> _, [_], _),
      do: {:ok, %{rows: [["read committed", nil]]}}

    def query("WITH quota_schema" <> _, [], deadline: _, log: false, telemetry_event: nil),
      do: {:ok, %{rows: [[false]]}}

    def query(_sql, _params, _opts),
      do: {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}}
  end

  setup do
    start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    :ok
  end

  test "shared configuration validates the adapter and timer options before IO" do
    for shared <- [
          [adapter: {Test, nil}],
          [adapter: {Probe, %{}}, lease_ms: 0],
          [adapter: {Probe, %{}}, timeout: :infinity]
        ] do
      assert_raise ArgumentError, ~r/RateLimiter shared/, fn ->
        RateLimiter.child_spec(name: __MODULE__, limits: %{"test" => [rpm: 1]}, shared: shared)
      end
    end

    assert_raise ArgumentError, ~r/:shared/, fn ->
      RateLimiter.child_spec(
        name: __MODULE__,
        limits: %{"test" => [rpm: 1]},
        max_queue: 1,
        shared: [adapter: {Probe, %{}}]
      )
    end

    name = limiter(:unconfigured, {Probe, %{owner: self()}}, limits: %{"elsewhere" => [rpm: 1]})
    assert {:ok, %{request_count: 1}} = ExAgent.run(agent(name, "unlimited"), "input")
    refute_received {:quota_acquire, _, _, _, _}
  end

  test "quota migration SQL accepts only version 1 and a valid direction" do
    for opts <- [[], [version: 2], [version: 1.0], [version: 1, version: 1]] do
      assert_raise ArgumentError, fn -> Postgres.migration_sql(:up, opts) end
    end

    for direction <- [:unknown] do
      assert_raise ArgumentError, fn -> Postgres.migration_sql(direction, version: 1) end
    end

    assert [_ | _] = Postgres.migration_sql(:up, version: 1)
    assert [_ | _] = Postgres.migration_sql(:down, version: 1)
  end

  test "a confirmed missing quota schema reaches both run paths without a C7 intent" do
    quota = Postgres.new(MissingQuotaRepo, scope: "missing")
    name = limiter(:missing_schema, {Postgres, quota})
    store = ets_store()
    agent = agent(name, model(self(), :forbidden, fn -> "unexpected" end))

    for stream? <- [false, true] do
      config = continuation(store)

      assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "input", continuation: config, stream_text: stream?)

      assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
      refute_received {:provider, _, _, _}
    end
  end

  test "reset reports the missing quota schema when a SQL error confirms it" do
    quota = Postgres.new(MissingQuotaRepo, scope: "missing")
    name = limiter(:missing_schema, {Postgres, quota})
    assert {:error, @migration_required} = RateLimiter.reset_cooldown(name, "test")
  end

  test "an initial Job records a confirmed quota schema refusal without releasing its claim" do
    quota = Postgres.new(MissingQuotaRepo, scope: "missing")
    name = limiter(:missing_job_schema, {Postgres, quota})
    store = Store.scoped(ets_store().store, JobAdmission.scope("missing-quota"))

    config =
      Map.merge(continuation(store), %{
        id: "job_schema",
        expires_at: System.system_time(:millisecond) + 30_000,
        job_result: true
      })

    agent = agent(name, model(self(), :forbidden, fn -> "unexpected" end))

    assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "input", continuation: config)

    assert {:ok, %{status: :claimed, effects: [], record: record}} =
             Continuation.get(store, config.id, diagnostics: true)

    assert get_in(record, ~w(execution progress job_refusal)) ==
             %{"reason" => "rate_limiter_migration_required", "version" => 1}

    forged = put_in(record, ~w(execution progress job_refusal retry_at), record["updated_at"])
    key = {store.namespace, :agent, config.id}

    assert {:error, :invalid_record} = Record.validate(forged, key)

    assert Enum.any?(record["receipts"], fn {_, receipt} ->
             receipt["operation"] == "job_hold_request" and
               receipt["revision"] == record["revision"] and receipt["state"] == "claimed"
           end)

    assert JobAdmission.refusal({:rate_limited, "test", :unknown}) == "unknown"
    assert JobAdmission.hold?("unknown")
    refute JobAdmission.refusal?("unknown")

    unknown = put_in(record, ~w(execution progress job_refusal), JobAdmission.hold("unknown"))
    assert :ok = Record.validate(unknown, key)
    assert JobAdmission.confirmed_hold?(unknown)
    assert JobAdmission.retry_at(unknown) == nil

    assert JobAdmission.diagnostics(unknown, :running) ==
             {%{type: "rate_limited", wait_ms: :unknown},
              "rate_limited (unknown), host recovery required"}

    forged_wake =
      put_in(unknown, ~w(execution progress job_refusal retry_at), record["updated_at"])

    assert {:error, :invalid_record} = Record.validate(forged_wake, key)

    refute_received {:provider, _, _, _}
  end

  @tag :postgres
  test "PostgreSQL distinguishes absent quota schema from a failed reset on a migrated schema" do
    start_private_quota_repo()
    quota = Postgres.new(ReplicaRepo, scope: "migration")
    name = limiter(:missing_schema, {Postgres, quota})
    store = Store.scoped({Store.Postgres, @repo}, Run.new_id("quota_migration"))
    config = %{continuation(store) | durability: :durable}
    agent = agent(name, model(self(), :provider, fn -> "healthy" end))

    assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "input", continuation: config, stream_text: true)

    assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
    assert {:error, @migration_required} = RateLimiter.reset_cooldown(name, "test")
    refute_received {:provider, _, _, _}

    assert %{status: :unverified} = quota_check(false)

    assert %{status: :missing, details: %{reason: :rate_limiter_migration_required, version: 1}} =
             quota_check()

    for sql <- Postgres.migration_sql(:up, version: 1), do: ReplicaRepo.query!(sql)
    assert %{status: :ok} = quota_check()
    assert :ok = RateLimiter.reset_cooldown(name, "test")
    assert {:ok, %{request_count: 1, output: "healthy"}} = ExAgent.run(agent, "input")

    ReplicaRepo.query!("""
    CREATE FUNCTION fail_quota_reset() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM 1 FROM unrelated_table;
      RETURN NULL;
    END;
    $$
    """)

    ReplicaRepo.query!("""
    CREATE TRIGGER fail_quota_reset BEFORE DELETE ON exagent_quota_cooldowns
    FOR EACH STATEMENT EXECUTE FUNCTION fail_quota_reset()
    """)

    assert {:error, :result_unconfirmed} = RateLimiter.reset_cooldown(name, "test")
    assert %{status: :ok} = quota_check()

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts RENAME COLUMN id TO old_id")

    assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "input")

    assert %{status: :missing} = quota_check()
  end

  @tag :postgres
  test "a missing settlement column stops quota admission and migration 1 repairs it in place" do
    start_private_quota_repo()
    statements = Postgres.migration_sql(:up, version: 1)
    for sql <- statements, do: ReplicaRepo.query!(sql)

    quota = Postgres.new(ReplicaRepo, scope: "partial")
    name = limiter(:partial_schema, {Postgres, quota}, limits: %{"test" => [concurrency: 1]})
    agent = agent(name, model(self(), :provider, fn -> "confirmed" end))

    assert {:ok, %{output: "confirmed", request_count: 1}} = ExAgent.run(agent, "before drift")
    assert_received {:provider, _, _, _}

    assert [[original, true]] =
             ReplicaRepo.query!("SELECT id, settled FROM exagent_quota_attempts").rows

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts DROP COLUMN usage_quality")

    assert %{status: :missing, details: %{reason: :rate_limiter_migration_required, version: 1}} =
             quota_check()

    for stream? <- [false, true] do
      assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "blocked", stream_text: stream?)
    end

    refute_received {:provider, _, _, _}
    assert {:error, @migration_required} = RateLimiter.reset_cooldown(name, "test")

    assert [[^original, true]] =
             ReplicaRepo.query!("SELECT id, settled FROM exagent_quota_attempts").rows

    for _ <- 1..2, sql <- statements, do: ReplicaRepo.query!(sql)
    assert %{status: :ok} = quota_check()
    assert :ok = RateLimiter.reset_cooldown(name, "test")

    for _ <- 1..2 do
      assert {:ok, %{output: "confirmed", request_count: 1}} = ExAgent.run(agent, "after repair")
      assert_received {:provider, _, _, _}
    end

    assert [[3, 3, 2]] =
             ReplicaRepo.query!("""
             SELECT count(*), count(*) FILTER (WHERE settled), count(usage_quality)
             FROM exagent_quota_attempts
             """).rows

    assert [[nil]] =
             ReplicaRepo.query!(
               "SELECT usage_quality FROM exagent_quota_attempts WHERE id = $1",
               [
                 original
               ]
             ).rows
  end

  @tag :postgres
  test "migration 1 restores charged_until without discarding existing attempts" do
    start_private_quota_repo()
    statements = Postgres.migration_sql(:up, version: 1)
    for sql <- statements, do: ReplicaRepo.query!(sql)
    quota = Postgres.new(ReplicaRepo, scope: "charge-repair")
    name = limiter(:missing_charge, {Postgres, quota})
    agent = agent(name, model(self(), :provider, fn -> "confirmed" end))
    assert {:ok, %{request_count: 1}} = ExAgent.run(agent, "before drift")
    assert_received {:provider, _, _, _}

    assert [[id, retained, true]] =
             ReplicaRepo.query!("SELECT id, retain_until, settled FROM exagent_quota_attempts").rows

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts DROP COLUMN charged_until")
    assert %{status: :missing} = quota_check()
    assert {:error, @migration_required} = RateLimiter.reset_cooldown(name, "test")

    assert {:error, %RunError{reason: @migration_required, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "blocked")

    refute_received {:provider, _, _, _}
    for _ <- 1..2, sql <- statements, do: ReplicaRepo.query!(sql)
    assert %{status: :ok} = quota_check()

    assert [[^id, ^retained, true]] =
             ReplicaRepo.query!("SELECT id, charged_until, settled FROM exagent_quota_attempts").rows

    assert :ok = RateLimiter.reset_cooldown(name, "test")
    assert {:ok, %{request_count: 1}} = ExAgent.run(agent, "after repair")
    assert [[2]] = ReplicaRepo.query!("SELECT count(*) FROM exagent_quota_attempts").rows
  end

  @tag :postgres
  test "Doctor and admission detect missing quota columns and indexes that migration 1 restores" do
    start_private_quota_repo()
    up = Postgres.migration_sql(:up, version: 1)
    for sql <- up, do: ReplicaRepo.query!(sql)

    quota = Postgres.new(ReplicaRepo, scope: "schema-objects")
    request = %{id: "probe", key: "test", limits: %{rpm: 1}, estimated_tokens: 1, ttl_ms: 30_000}

    columns = [
      {"exagent_quota_attempts",
       ~w(bucket id expires_at charged_until retain_until estimated_tokens usage_tokens usage_quality settled)},
      {"exagent_quota_cooldowns", ~w(bucket until_at)}
    ]

    drift =
      for {table, fields} <- columns, field <- fields do
        "ALTER TABLE #{table} DROP COLUMN #{field}"
      end

    drift =
      drift ++
        [
          "ALTER TABLE exagent_quota_attempts DROP CONSTRAINT exagent_quota_attempts_pkey",
          "ALTER TABLE exagent_quota_cooldowns DROP CONSTRAINT exagent_quota_cooldowns_pkey",
          "DROP INDEX exagent_quota_bucket",
          "DROP INDEX exagent_quota_expiry",
          "DROP INDEX exagent_quota_cooldown_expiry"
        ]

    for sql <- drift do
      ReplicaRepo.query!(sql)
      assert %{status: :missing} = quota_check()
      assert {:error, @migration_required} = Postgres.acquire(quota, request, 1_000)
      for _ <- 1..2, ddl <- up, do: ReplicaRepo.query!(ddl)
      assert %{status: :ok} = quota_check()
    end

    assert :ok = Postgres.acquire(quota, request, 1_000)
  end

  for columns <- [~w(usage_tokens), ~w(usage_tokens usage_quality), ~w(usage_tokens settled)] do
    @lost_columns columns
    @tag :postgres
    test "repair after losing #{Enum.join(columns, " and ")} keeps a live reported TPM charge" do
      start_private_quota_repo()
      up = Postgres.migration_sql(:up, version: 1)
      for sql <- up, do: ReplicaRepo.query!(sql)
      quota = Postgres.new(ReplicaRepo, scope: "lost-usage")

      reported = request(%{tpm: 500}, 10)
      unknown = %{request(reported.limits, 10) | key: "known-unknown"}
      unused = %{request(reported.limits, 10) | key: "known-unused"}
      pending = %{request(reported.limits, 10) | key: "pending"}
      next = request(reported.limits, 10)

      for attempt <- [reported, unknown, unused, pending] do
        assert :ok = Postgres.acquire(quota, attempt, @budget)
      end

      assert :ok =
               Postgres.settle(
                 quota,
                 reported.key,
                 reported.id,
                 {:attempted, {:reported, 1_000}, nil},
                 @budget
               )

      assert :ok =
               Postgres.settle(
                 quota,
                 unknown.key,
                 unknown.id,
                 {:attempted, :unknown, nil},
                 @budget
               )

      assert :ok = Postgres.settle(quota, unused.key, unused.id, :unused, @budget)
      assert {:deny, _} = Postgres.acquire(quota, next, @budget)

      for column <- @lost_columns do
        ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts DROP COLUMN #{column}")
      end

      assert {:error, @migration_required} = Postgres.acquire(quota, next, @budget)
      for _ <- 1..2, sql <- up, do: ReplicaRepo.query!(sql)
      assert {:deny, wait} = Postgres.acquire(quota, next, @budget)
      assert wait in 1..60_000
      assert :ok = Postgres.acquire(quota, request(%{rpm: 10}), @budget)

      unknown_usage = if "usage_quality" in @lost_columns, do: "NaN", else: nil
      pending_usage = if "settled" in @lost_columns, do: "NaN", else: nil

      for {attempt, usage} <- [
            {reported, "NaN"},
            {unknown, unknown_usage},
            {unused, nil},
            {pending, pending_usage}
          ] do
        assert [[^usage]] =
                 ReplicaRepo.query!(
                   "SELECT usage_tokens::text FROM exagent_quota_attempts WHERE id = $1",
                   [attempt.id]
                 ).rows
      end

      ReplicaRepo.query!(
        "UPDATE exagent_quota_attempts SET charged_until = statement_timestamp() WHERE id = $1",
        [reported.id]
      )

      assert :ok = Postgres.acquire(quota, next, @budget)
    end
  end

  @tag :postgres
  test "admission, reset and Doctor detect a missing settled default and repair holds live permits" do
    start_private_quota_repo()
    up = Postgres.migration_sql(:up, version: 1)
    for sql <- up, do: ReplicaRepo.query!(sql)
    quota = Postgres.new(ReplicaRepo, scope: "settled-default")
    first = request(%{concurrency: 1})
    second = request(first.limits)
    third = request(first.limits)

    for drift <- [
          "ALTER COLUMN settled DROP DEFAULT",
          "ALTER COLUMN settled SET DEFAULT true",
          "ALTER COLUMN settled DROP NOT NULL"
        ] do
      ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts " <> drift)

      assert %{status: :missing, details: %{reason: :rate_limiter_migration_required, version: 1}} =
               quota_check()

      assert {:error, @migration_required} = Postgres.acquire(quota, first, @budget)
      assert {:error, @migration_required} = Postgres.reset_cooldown(quota, first.key, @budget)
      for sql <- up, do: ReplicaRepo.query!(sql)
    end

    assert :ok = Postgres.acquire(quota, first, @budget)

    ReplicaRepo.query!("""
    ALTER TABLE exagent_quota_attempts
      ALTER COLUMN settled DROP NOT NULL, ALTER COLUMN settled DROP DEFAULT
    """)

    ReplicaRepo.query!("UPDATE exagent_quota_attempts SET settled = NULL WHERE id = $1", [
      first.id
    ])

    for attempt <- [second, third] do
      assert {:error, @migration_required} = Postgres.acquire(quota, attempt, @budget)
    end

    for _ <- 1..2, sql <- up, do: ReplicaRepo.query!(sql)
    assert %{status: :ok} = quota_check()
    assert :ok = Postgres.reset_cooldown(quota, first.key, @budget)
    assert {:deny, _} = Postgres.acquire(quota, second, @budget)
    assert :ok = Postgres.settle(quota, first.key, first.id, :unused, @budget)
    assert :ok = Postgres.acquire(quota, second, @budget)
    assert {:deny, _} = Postgres.acquire(quota, third, @budget)
  end

  @tag :postgres
  test "repair preserves unknown estimates and unattributed charges conservatively" do
    start_private_quota_repo()
    up = Postgres.migration_sql(:up, version: 1)
    for sql <- up, do: ReplicaRepo.query!(sql)
    quota = Postgres.new(ReplicaRepo, scope: "repair-evidence")

    request = %{
      id: "first",
      key: "test",
      limits: %{tpm: 100},
      estimated_tokens: 20,
      ttl_ms: 30_000
    }

    assert :ok = Postgres.acquire(quota, request, 1_000)

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts DROP COLUMN estimated_tokens")
    for sql <- up, do: ReplicaRepo.query!(sql)

    assert [["NaN"]] =
             ReplicaRepo.query!("SELECT estimated_tokens::text FROM exagent_quota_attempts").rows

    assert {:deny, delay} = Postgres.acquire(quota, %{request | id: "denied"}, 1_000)
    assert delay > 0

    assert :ok = Postgres.acquire(quota, %{request | id: "second", key: "another"}, 1_000)

    assert :ok =
             Postgres.settle(quota, "another", "second", {:attempted, :unknown, 120_000}, 1_000)

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts DROP COLUMN bucket")
    ReplicaRepo.query!("ALTER TABLE exagent_quota_cooldowns DROP COLUMN bucket")
    for _ <- 1..2, sql <- up, do: ReplicaRepo.query!(sql)
    assert %{status: :ok} = quota_check()

    assert [[2, 2]] =
             ReplicaRepo.query!(
               "SELECT count(*), count(DISTINCT bucket) FROM exagent_quota_attempts"
             ).rows

    assert :ok = Postgres.reset_cooldown(quota, "another", 1_000)

    assert {:deny, delay} =
             Postgres.acquire(quota, %{request | id: "held", key: "unrelated"}, 1_000)

    assert delay > 0
  end

  @tag :postgres
  test "the quota schema probe reads the catalogue without executing row policies" do
    schema = start_private_quota_repo()
    role = schema <> "_reader"
    @repo.query!("CREATE ROLE #{role}")

    on_exit(fn ->
      @repo.query!("DROP OWNED BY #{role}")
      @repo.query!("DROP ROLE #{role}")
    end)

    for sql <- Postgres.migration_sql(:up, version: 1), do: ReplicaRepo.query!(sql)

    ReplicaRepo.query!("""
    CREATE FUNCTION broken_quota_policy() RETURNS boolean IMMUTABLE LANGUAGE plpgsql AS $$
    BEGIN
      RETURN EXISTS (SELECT 1 FROM missing_policy_table);
    END;
    $$
    """)

    ReplicaRepo.query!("ALTER TABLE exagent_quota_attempts ENABLE ROW LEVEL SECURITY")

    ReplicaRepo.query!(
      "CREATE POLICY probe ON exagent_quota_attempts USING (broken_quota_policy())"
    )

    ReplicaRepo.query!("GRANT USAGE ON SCHEMA #{schema} TO #{role}")
    ReplicaRepo.query!("GRANT SELECT ON ALL TABLES IN SCHEMA #{schema} TO #{role}")

    ReplicaRepo.checkout(fn ->
      ReplicaRepo.query!("SET ROLE #{role}")

      try do
        assert {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} =
                 ReplicaRepo.query("SELECT id FROM exagent_quota_attempts LIMIT 0")

        assert %{status: :ok} = quota_check()
        quota = Postgres.new(ReplicaRepo, scope: "policy")

        assert {:error, :rate_limiter_unavailable} =
                 Postgres.acquire(quota, request(%{}), @budget)
      after
        ReplicaRepo.query!("RESET ROLE")
      end
    end)
  end

  defp start_private_quota_repo do
    schema = "quota_migration_#{System.unique_integer([:positive])}"
    @repo.query!("CREATE SCHEMA #{schema}")
    on_exit(fn -> @repo.query!("DROP SCHEMA #{schema} CASCADE") end)

    opts = Keyword.take(@repo.config(), [:username, :password, :database, :hostname, :port])
    start_supervised!({ReplicaRepo, [parameters: [search_path: schema], pool_size: 2] ++ opts})
    schema
  end

  defp quota_check(probe? \\ true) do
    ExAgent.Mix.Doctor.report(:exagent, quota_repo: ReplicaRepo, check_quota: probe?).checks
    |> Enum.find(&(&1.id == "quota.postgres"))
  end

  test "first permit ACK orders the C7 intent and bounds the physical attempt" do
    store = ets_store()
    config = continuation(store)

    name =
      limiter(:ack, {Probe, %{owner: self(), hold: :acquire}}, lease_ms: 20_000, timeout: 2_500)

    owner = self()

    model =
      model(owner, :first, fn ->
        receive do
          :answer -> "confirmed"
        end
      end)

    task = Task.async(fn -> ExAgent.run(agent(name, model), "input", continuation: config) end)
    assert_receive {:quota_acquire, worker, %{id: id, ttl_ms: ttl}, budget, :ok}, @budget
    assert budget in 1..2_500
    assert ttl in 1..20_000
    assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
    refute_received {:provider, _, _, _}
    send(worker, :ack)

    assert_receive {:provider, :first, provider, deadline}, @budget
    assert deadline <= System.monotonic_time(:millisecond) + 20_000

    assert {:ok, %{effects: [%{kind: :model, phase: :intent, state: :running}]}} =
             Continuation.get(store, config.id)

    send(provider, :answer)
    assert {:ok, %{output: "confirmed", request_count: 1}} = Task.await(task)
    assert_receive {:quota_settle, _, "test", ^id, {:attempted, _, nil}}
    assert {:ok, %{status: :completed, effects: [_]}} = Continuation.get(store, config.id)
  end

  test "a shared acquisition bounded by the run deadline leaves no C7 intent" do
    store = ets_store()
    config = continuation(store)
    name = limiter(:deadline, {Probe, %{owner: self(), hold: :acquire}})
    deadline = System.monotonic_time(:millisecond) + 1_200
    agent = agent(name, model(self(), :forbidden, fn -> "unexpected" end))

    task =
      Task.async(fn ->
        ExAgent.run(agent, "input", continuation: config, deadline: deadline, stream_text: true)
      end)

    assert_receive {:quota_acquire, worker, %{ttl_ms: ttl}, budget, :ok}, @budget
    assert budget in 1..1_200
    assert ttl in 1..1_200
    ref = Process.monitor(worker)

    assert {:error, %RunError{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
             Task.await(task)

    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
    assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
    refute_received {:provider, _, _, _}
  end

  test "an expired shared permit between C7 intent and dispatch proves unused quota" do
    store = ets_store()
    config = continuation(store)
    name = limiter(:expiry, {Probe, %{owner: self()}}, lease_ms: 1_200)
    owner = self()
    agent = %{agent(name, model(owner, :forbidden, fn -> "unexpected" end)) | name: config.id}
    observe_intent(config.id, owner)

    task = Task.async(fn -> ExAgent.run(agent, "input", continuation: config) end)
    assert_receive {:quota_acquire, _, %{id: id, ttl_ms: ttl}, _, :ok}, @budget
    assert_receive {:after_intent, runner}, @budget
    assert {:ok, %{effects: [%{state: :running}]}} = Continuation.get(store, config.id)

    Process.sleep(ttl + 1)
    send(runner, :dispatch)
    assert {:error, %RunError{reason: :deadline_exceeded}} = Task.await(task)
    assert_receive {:quota_settle, _, "test", ^id, :unused}, @budget
    refute_received {:provider, _, _, _}
  end

  test "a late settlement reuses the attempt identity and preserves observed usage" do
    first = :atomics.new(1, [])
    name = limiter(:settlement, {Probe, %{owner: self(), first_settlement: first}})
    usage = %Usage{input_tokens: 7, output_tokens: 3}
    response = response("observed", usage)
    agent = agent(name, %Test{script: [response]})
    deadline = System.monotonic_time(:millisecond) + 1_200

    task = Task.async(fn -> ExAgent.run(agent, "input", deadline: deadline) end)
    assert_receive {:quota_acquire, _, %{id: id}, _, :ok}, @budget

    assert_receive {:quota_settle, worker, "test", ^id, {:attempted, {:reported, 10}, nil}},
                   @budget

    assert {:error, %RunError{reason: :deadline_exceeded, partial: partial}} = Task.await(task)
    assert %Usage{input_tokens: 7, output_tokens: 3} = partial.usage
    assert Message.Response.text(partial.pending_response) == "observed"

    assert_receive {:quota_settle, retry, "test", ^id, {:attempted, {:reported, 10}, nil}},
                   @budget

    assert retry != worker
  end

  test "an adapter timeout before the permit deadline retries settlement in a stream" do
    first = :atomics.new(1, [])

    name =
      limiter(:settlement_timeout, {Probe, %{owner: self(), first_settlement: first}},
        lease_ms: 10_000,
        timeout: 400
      )

    response = response("observed", %Usage{input_tokens: 7, output_tokens: 3})
    agent = agent(name, %Test{script: [response]})

    assert {:ok, %{output: "observed", request_count: 1}} =
             ExAgent.run(agent, "input", stream_text: true)

    assert_receive {:quota_acquire, _, %{id: id}, _, :ok}, @budget

    assert_receive {:quota_settle, worker, "test", ^id, {:attempted, {:reported, 10}, nil}},
                   @budget

    refute Process.alive?(worker)

    assert_receive {:quota_settle, _, "test", ^id, {:attempted, {:reported, 10}, nil}}, @budget
  end

  test "settlement retries back off within the permit deadline" do
    owner = self()

    settle = fn _, _, _, _ ->
      send(owner, {:settlement_at, System.monotonic_time(:millisecond)})
      {:error, :rate_limiter_unavailable}
    end

    event = [:exagent, :rate_limiter, :settlement_retry]
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _, measurements, metadata, owner -> send(owner, {:retry, measurements, metadata}) end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    name =
      limiter(:bounded_settlement, {Probe, %{owner: owner, settle: settle}}, lease_ms: 1_500)

    assert {:ok, permit} = RateLimiter.reserve(name, {"test", "test"}, 1, 32, nil)
    deadline = RateLimiter.attempt_deadline(permit, nil)
    assert :ok = RateLimiter.dispatch(permit)
    assert :ok = RateLimiter.started(permit)
    assert {:error, :rate_limiter_unavailable} = RateLimiter.finish(permit, {nil, nil})

    assert_receive {:retry, %{count: 1, delay_ms: first}, %{key: "test"}}, @budget
    assert_receive {:retry, %{count: 1, delay_ms: second}, %{key: "test"}}, @budget
    assert first > 0 and second > first

    receive do
      {:settlement_at, at} when at >= deadline -> flunk("Settlement began after permit expiry")
    after
      2_500 -> :ok
    end
  end

  for stream? <- [false, true] do
    @tag stream?: stream?
    test "fallback skips a confirmed denial before the C7 intent (stream: #{stream?})",
         %{stream?: stream?} do
      store = ets_store()
      config = continuation(store)
      primary = {"test", "primary"}
      backup = {"test", "backup"}

      name =
        limiter(
          :fallback_ack,
          {Probe, %{owner: self(), replies: %{primary => {:deny, 750}}, hold_key: backup}},
          limits: %{primary => [rpm: 1], backup => [rpm: 1]}
        )

      usage = Usage.normalized(%{input_tokens: 2, output_tokens: 3})
      answer = response("backup", usage)
      first = named_model("primary", "unexpected")
      second = named_model("backup", answer)
      group = Fallback.new(models: [first, second], fallback_on_quota_denial: true)

      config = %{
        config
        | model_codec: %{
            dump: fn %{models: [first, second]} ->
              {:ok, %{"indices" => [first.index, second.index]}}
            end,
            load: fn group, %{"indices" => [a, b]} ->
              [first, second] = group.models
              {:ok, %{group | models: [%{first | index: a}, %{second | index: b}]}}
            end
          }
      }

      task =
        Task.async(fn ->
          ExAgent.run(agent(name, group), "input", stream_text: stream?, continuation: config)
        end)

      assert_receive {:quota_acquire, _, %{key: ^primary}, _, {:deny, 750}}, @budget
      assert_receive {:quota_acquire, worker, %{key: ^backup, id: id}, _, :ok}, @budget
      assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
      refute_received {:provider, _, _, _}
      send(worker, :ack)

      assert {:ok, %{output: "backup", request_count: 1, usage_status: :complete}} =
               Task.await(task)

      assert_received {:provider, "backup", _, _}
      assert_received {:quota_settle, _, ^backup, ^id, {:attempted, {:normalized, 5}, nil}}

      assert {:ok, %{status: :completed, effects: [%{kind: :model}]}} =
               Continuation.get(store, config.id)

      refute_received {:quota_acquire, _, _, _, _}
      refute_received {:quota_settle, _, _, _, _}
      refute_received {:provider, _, _, _}
    end

    @tag stream?: stream?
    test "fallback stops on an unconfirmed quota acknowledgement (stream: #{stream?})",
         %{stream?: stream?} do
      keys = for label <- ~w(blocked uncertain backup), do: {"test", label}
      [blocked, uncertain, _] = keys
      replies = %{blocked => {:deny, 750}, uncertain => {:error, :result_unconfirmed}}

      name =
        limiter(:fallback_unconfirmed, {Probe, %{owner: self(), replies: replies}},
          limits: Map.new(keys, &{&1, [rpm: 1]})
        )

      group =
        Fallback.new(
          models: for({_, label} <- keys, do: named_model(label, "unexpected")),
          fallback_on_quota_denial: true
        )

      assert {:error, %RunError{reason: :rate_limiter_unavailable, partial: %{request_count: 0}}} =
               ExAgent.run(agent(name, group), "input", stream_text: stream?)

      assert_received {:quota_acquire, _, %{key: ^blocked}, _, {:deny, 750}}
      assert_received {:quota_acquire, _, %{key: ^uncertain}, _, {:error, :result_unconfirmed}}
      refute_received {:quota_acquire, _, _, _, _}
      refute_received {:quota_settle, _, _, _, _}
      refute_received {:provider, _, _, _}
    end

    @tag stream?: stream?
    test "a later quota denial skips its leaf without adding a charge (stream: #{stream?})",
         %{stream?: stream?} do
      [first_key, blocked, last_key] =
        keys = for label <- ~w(first blocked last), do: {"test", label}

      name =
        limiter(
          :fallback_after_dispatch,
          {Probe, %{owner: self(), replies: %{blocked => {:deny, 750}}}},
          limits: Map.new(keys, &{&1, [tpm: 1_000]})
        )

      failure = %RequestError{provider: :test, reason: :busy, status: 429}
      first = named_model("first", Test.stream([], {:error, failure}))
      denied = named_model("blocked", "unexpected")
      last = named_model("last", response("last", %Usage{input_tokens: 2, output_tokens: 3}))

      group =
        Fallback.new(
          models: [first, Fallback.new(models: [denied]), last],
          max_retries: 0,
          fallback_on_quota_denial: true
        )

      assert {:ok, %{output: "last", request_count: 1, usage_status: :partial, usage: usage}} =
               ExAgent.run(agent(name, group), "input", stream_text: stream?)

      assert usage.output_tokens == 3
      assert usage.accounting["availability"]["output"] == "partial"
      assert_received {:quota_acquire, _, %{key: ^first_key, id: first_id}, _, :ok}
      assert_received {:quota_settle, _, ^first_key, ^first_id, {:attempted, :unknown, nil}}
      assert_received {:quota_acquire, _, %{key: ^blocked}, _, {:deny, 750}}
      assert_received {:quota_acquire, _, %{key: ^last_key, id: last_id}, _, :ok}
      assert_received {:quota_settle, _, ^last_key, ^last_id, {:attempted, {:reported, 5}, nil}}
      assert last_id != first_id
      assert_received {:provider, "first", _, _}
      assert_received {:provider, "last", _, _}
      refute_received {:quota_acquire, _, _, _, _}
      refute_received {:quota_settle, _, _, _, _}
      refute_received {:provider, _, _, _}
    end

    @tag stream?: stream?
    test "fallback reserves a fresh permit for each retry and backup (stream: #{stream?})",
         %{stream?: stream?} do
      name = limiter(:fallback, {Probe, %{owner: self()}}, limits: %{"test" => [tpm: 1_000]})
      failure = %RequestError{provider: :test, reason: :busy, status: 500}

      response = response("backup", Usage.normalized(%{input_tokens: 2, output_tokens: 3}))

      primary = %Test{script: List.duplicate(Test.stream([], {:error, failure}), 2)}
      backup = %Test{script: [response]}

      group =
        Fallback.new(
          models: [Fallback.new(models: [primary], max_retries: 1, backoff_ms: 0), backup],
          max_retries: 0
        )

      assert {:ok, %{output: "backup", request_count: 1}} =
               ExAgent.run(agent(name, group), "input", stream_text: stream?)

      ids =
        for usage <- [:unknown, :unknown, {:normalized, 5}] do
          assert_receive {:quota_acquire, _, %{id: id, estimated_tokens: tokens}, _, :ok}
          assert tokens > 32
          assert_receive {:quota_settle, _, "test", ^id, {:attempted, ^usage, nil}}
          id
        end

      assert length(Enum.uniq(ids)) == 3
      refute_received {:quota_acquire, _, _, _, _}
    end
  end

  test "a nested opt-in authorizes its own leaves and preserves the outer refusal policy" do
    keys = for name <- ~w(blocked first outer backup), do: {"test", name}
    [blocked, _first, outer, _backup] = keys
    replies = %{blocked => {:deny, 750}, outer => {:deny, 250}}

    name =
      limiter(:nested_scope, {Probe, %{owner: self(), replies: replies}},
        limits: Map.new(keys, &{&1, [rpm: 1]})
      )

    failure = %RequestError{provider: :test, reason: :busy, status: 429}

    inner =
      Fallback.new(
        models: [
          named_model("blocked", "unexpected"),
          named_model("first", Test.stream([], {:error, failure}))
        ],
        max_retries: 0,
        fallback_on_quota_denial: true
      )

    group =
      Fallback.new(
        models: [inner, named_model("outer", "unexpected"), named_model("backup", "unexpected")],
        max_retries: 0
      )

    assert {:error, %RunError{reason: {:rate_limited, ^outer, 250}, partial: %{request_count: 1}}} =
             ExAgent.run(agent(name, group), "input")

    assert_received {:provider, "first", _, _}
    refute_received {:provider, _, _, _}
  end

  test "Flow certifies a shared quota refusal and continues its collect policy" do
    store = ets_store()

    config =
      Map.take(continuation(store), [:store, :id, :policy, :durability, :expires_at, :lease_ms])

    owner = self()
    name = limiter(:flow, {Probe, %{owner: owner, reply: {:deny, :infinity}}})
    blocked = agent(name, model(owner, :forbidden, fn -> "unexpected" end))
    other = ExAgent.new(model: %Test{label: "done"})

    flow =
      Flow.new(
        id: "shared-quota",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        max_concurrency: 1,
        steps: [step("A", blocked), step("B", other)]
      )

    assert {:ok, result} = Flow.run(flow, "input", continuation: config)

    assert [
             %{status: :failed, error: %{"details" => %{"reason" => "rate_limited"}}},
             %{status: :succeeded, output: "done"}
           ] = result.steps

    assert {:ok, %{effects: [%{kind: :model}]}} = Continuation.get(store, config.id)
    assert {:ok, ^result} = Flow.resume(flow, result.continuation, continuation: config)
    refute_received {:provider, _, _, _}
  end

  describe "PostgreSQL" do
    @describetag :postgres

    setup do
      for sql <- Postgres.migration_sql(:up, version: 1), do: @repo.query!(sql)
      opts = Keyword.take(@repo.config(), [:username, :password, :database, :hostname, :port])
      start_supervised!({ReplicaRepo, [pool_size: 2] ++ opts})
      scope = Run.new_id("shared_account")

      %{
        a: Postgres.new(@repo, scope: scope),
        b: Postgres.new(ReplicaRepo, scope: scope),
        scope: scope
      }
    end

    test "two Registry limiters on separate pools cannot dispatch simultaneously at concurrency one",
         %{a: a, b: b} do
      first = limiter(:replica_a, {Postgres, a})
      second = limiter(:replica_b, {Postgres, b})
      owner = self()

      hold =
        model(owner, :first, fn ->
          receive do
            :answer -> "first"
          end
        end)

      task = Task.async(fn -> ExAgent.run(agent(first, hold), "input") end)
      assert_receive {:provider, :first, provider, _}, @budget

      other = agent(second, model(owner, :second, fn -> "second" end))

      assert {:error,
              %RunError{reason: {:rate_limited, "test", wait}, partial: %{request_count: 0}}} =
               ExAgent.run(other, "input", stream_text: true)

      assert wait > 0
      refute_received {:provider, :second, _, _}
      send(provider, :answer)
      assert {:ok, %{output: "first"}} = Task.await(task)
      assert {:ok, %{output: "second"}} = ExAgent.run(other, "input", stream_text: true)
      assert_received {:provider, :second, _, _}
    end

    test "a refused settlement is retried with the same charge and frees the other replica", %{
      a: a,
      b: b
    } do
      owner = self()
      calls = :atomics.new(1, [])

      settle = fn key, id, outcome, timeout ->
        case :atomics.add_get(calls, 1, 1) do
          1 ->
            {:error, :rate_limiter_unavailable}

          2 ->
            receive do
              :commit_settlement -> :ok
            end

            :ok = Postgres.settle(a, key, id, outcome, timeout)
            send(owner, {:settlement_committed, self()})
            {:error, :result_unconfirmed}

          3 ->
            result = Postgres.settle(a, key, id, outcome, timeout)
            send(owner, {:settlement_confirmed, result})
            result
        end
      end

      first = limiter(:refused_settlement, {Probe, %{owner: owner, backend: a, settle: settle}})
      second = limiter(:replica_b, {Postgres, b})
      usage = %Usage{input_tokens: 7, output_tokens: 3}
      model = %Test{script: [response("observed", usage)]}

      assert {:ok,
              %{output: "observed", request_count: 1, usage: %{input_tokens: 7, output_tokens: 3}}} =
               ExAgent.run(agent(first, model), "input")

      assert_receive {:quota_acquire, _, %{id: id} = request, _, :ok}, @budget
      outcome = {:attempted, {:reported, 10}, nil}
      assert_receive {:quota_settle, _, "test", ^id, ^outcome}, @budget
      assert_receive {:quota_settle, retry, "test", ^id, ^outcome}, @budget
      assert [[_, nil, nil, false]] = receipt(request)

      other = agent(second, "second")
      assert {:error, %RunError{reason: {:rate_limited, "test", _}}} = ExAgent.run(other, "input")

      send(retry, :commit_settlement)
      assert_receive {:settlement_committed, ^retry}, @budget
      assert_receive {:quota_settle, _, "test", ^id, ^outcome}, @budget
      assert_receive {:settlement_confirmed, :ok}, @budget
      assert [[_, "10", "reported", true]] = receipt(request)
      assert :atomics.get(calls, 1) == 3
      assert {:ok, %{output: "second"}} = ExAgent.run(other, "input")
    end

    test "a committed quota ACK lost before the C7 intent leaves a hold and no model effect",
         %{a: a, b: b} do
      store = Store.scoped({Store.Postgres, @repo}, Run.new_id("quota_store"))
      config = %{continuation(store) | durability: :durable}
      name = limiter(:lost_ack, {Probe, %{owner: self(), hold: :acquire, backend: a}})
      other = limiter(:replica_b, {Postgres, b})
      model = model(self(), :unconfirmed, fn -> "unexpected" end)
      task = Task.async(fn -> ExAgent.run(agent(name, model), "input", continuation: config) end)

      assert_receive {:quota_acquire, worker, %{id: id}, _, :ok}, @budget
      assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
      assert [[false]] = rows("SELECT settled FROM exagent_quota_attempts WHERE id = $1", [id])
      Process.exit(worker, :kill)

      assert {:error, %RunError{reason: :rate_limiter_unavailable, partial: %{request_count: 0}}} =
               Task.await(task)

      assert {:ok, %{effects: []}} = Continuation.get(store, config.id)

      assert {:error, %RunError{reason: {:rate_limited, "test", _}}} =
               ExAgent.run(agent(other, model), "input")

      refute_received {:provider, _, _, _}
    end

    test "one statement under the bucket lock reads committed occupancy and inserts the grant", %{
      b: b,
      scope: scope
    } do
      owner = self()
      a = Postgres.new(InsertBarrierRepo, scope: scope)
      first_request = request(%{concurrency: 1})

      first =
        Task.async(fn ->
          Process.put(InsertBarrierRepo, owner)
          Postgres.acquire(a, first_request, @budget)
        end)

      assert_receive {:before_commit, worker}, @budget
      assert [] = receipt(first_request)
      assert Task.yield(first, 0) == nil
      second = Task.async(fn -> Postgres.acquire(b, request(%{concurrency: 1}), @budget) end)

      assert eventually(fn ->
               sql =
                 "SELECT EXISTS (SELECT FROM pg_locks WHERE locktype = 'advisory' AND NOT granted)"

               @repo.query!(sql, [], log: false).rows == [[true]]
             end)

      send(worker, :commit)
      assert :ok = Task.await(first)
      assert {:deny, _} = Task.await(second)
      assert [[_, nil, nil, false]] = receipt(first_request)

      assert_received {:quota_statement, ^worker, lock}
      assert lock =~ "pg_advisory_xact_lock"
      assert_received {:quota_statement, ^worker, admission}
      assert admission =~ "INSERT INTO exagent_quota_attempts"
      refute_received {:quota_statement, ^worker, _}
    end

    test "a refused fallback attempt cannot reuse the first provider permit", %{a: a} do
      name = limiter(:fallback_db, {Postgres, a}, limits: %{"test" => [rpm: 1]})
      owner = self()
      failure = %RequestError{provider: :test, reason: :busy, status: 500}
      primary = model(owner, :primary, fn -> Test.stream([], {:error, failure}) end)
      backup = model(owner, :backup, fn -> "unexpected" end)
      group = Fallback.new(models: [primary, backup], max_retries: 0)

      assert {:error, %RunError{reason: {:rate_limited, "test", _}, partial: %{request_count: 1}}} =
               ExAgent.run(agent(name, group), "input", stream_text: true)

      assert_received {:provider, :primary, _, _}
      refute_received {:provider, :backup, _, _}
    end

    test "expiry releases concurrency while an unconfirmed attempt still consumes RPM", %{
      a: a,
      b: b
    } do
      first = request(%{rpm: 2, concurrency: 1})
      second = request(first.limits)
      assert :ok = Postgres.acquire(a, first, @budget)
      assert {:deny, _} = Postgres.acquire(b, second, @budget)

      assert [[60_000]] =
               rows(
                 """
                 SELECT extract(epoch FROM charged_until - expires_at)::bigint * 1000
                 FROM exagent_quota_attempts WHERE id = $1
                 """,
                 [first.id]
               )

      @repo.query!(
        "UPDATE exagent_quota_attempts SET expires_at = clock_timestamp() WHERE id = $1",
        [first.id]
      )

      assert :ok = Postgres.acquire(b, second, @budget)
      assert :ok = Postgres.settle(b, second.key, second.id, {:attempted, :unknown, nil}, @budget)
      assert {:deny, wait} = Postgres.acquire(a, request(first.limits), @budget)
      assert wait in 1..60_000
    end

    test "first settlement wins, unknown keeps the estimate and a duplicate grant cannot dispatch",
         %{a: a, b: b} do
      first = request(%{tpm: 100}, 80)
      too_large = request(first.limits, 101)
      assert {:deny, :infinity} = Postgres.acquire(a, too_large, @budget)
      assert :ok = Postgres.acquire(a, first, @budget)
      assert {:deny, _} = Postgres.acquire(b, request(first.limits, 30), @budget)

      assert :ok =
               Postgres.settle(
                 b,
                 first.key,
                 first.id,
                 {:attempted, {:normalized, 20}, nil},
                 @budget
               )

      assert {:error, :rate_limiter_unavailable} =
               Postgres.acquire(b, %{first | estimated_tokens: 1}, @budget)

      assert :ok =
               Postgres.settle(
                 a,
                 first.key,
                 first.id,
                 {:attempted, {:reported, 0}, 4_294_967_296},
                 @budget
               )

      assert [["80", "20", "normalized", true]] = receipt(first)

      second = request(first.limits, 80)
      assert :ok = Postgres.acquire(b, second, @budget)
      assert :ok = Postgres.settle(a, second.key, second.id, {:attempted, :unknown, nil}, @budget)
      assert [["80", nil, "unknown", true]] = receipt(second)
      assert {:deny, _} = Postgres.acquire(a, request(first.limits, 1), @budget)
    end

    test "a shared cooldown reset keeps RPM charges and an unused release restores them", %{
      a: a,
      b: b
    } do
      first = request(%{rpm: 2})
      used = request(first.limits)
      assert :ok = Postgres.acquire(a, first, @budget)
      assert :ok = Postgres.acquire(b, used, @budget)

      assert :ok =
               Postgres.settle(
                 b,
                 used.key,
                 used.id,
                 {:attempted, {:reported, 0}, 4_294_967_296},
                 @budget
               )

      assert [["1", "0", "reported", true]] = receipt(used)
      assert {:deny, :infinity} = Postgres.acquire(b, request(first.limits), @budget)

      name = limiter(:reset, {Postgres, b}, limits: %{"test" => [rpm: 2]})
      assert :ok = RateLimiter.reset_cooldown(name, "test")
      assert {:deny, wait} = Postgres.acquire(a, request(first.limits), @budget)
      assert is_integer(wait) and wait > 0
      assert :ok = Postgres.settle(a, first.key, first.id, :unused, @budget)
      assert :ok = Postgres.acquire(b, request(first.limits), @budget)
    end

    test "shared admission preserves token and count ceilings larger than bigint", %{a: a, b: b} do
      limit = 2 ** 128
      limits = %{tpm: limit, rpm: limit, concurrency: limit}
      first = request(limits, limit - 1)

      assert :ok = Postgres.acquire(a, first, @budget)
      assert {:deny, wait} = Postgres.acquire(b, request(limits, 2), @budget)
      assert is_integer(wait) and wait > 0
      assert {:deny, :infinity} = Postgres.acquire(b, request(limits, limit + 1), @budget)
      assert :ok = Postgres.acquire(b, request(limits, 1), @budget)
    end

    test "bounded cleanup preserves live attempts and late settlement cannot recreate a receipt",
         %{a: a} do
      old = request(%{rpm: 2})
      live = request(old.limits)
      assert :ok = Postgres.acquire(a, old, @budget)
      assert :ok = Postgres.acquire(a, live, @budget)

      @repo.query!(
        "UPDATE exagent_quota_attempts SET retain_until = clock_timestamp() WHERE id = $1",
        [old.id]
      )

      assert {:ok, count} = Postgres.cleanup_expired(@repo, 1000)
      assert count >= 1
      assert [] = receipt(old)
      assert [[_, nil, nil, false]] = receipt(live)

      assert :ok =
               Postgres.settle(
                 a,
                 old.key,
                 old.id,
                 {:attempted, {:reported, 0}, 4_294_967_296},
                 @budget
               )

      assert [] = receipt(old)
      assert :ok = Postgres.acquire(a, request(old.limits), @budget)
    end
  end

  defp limiter(key, adapter, opts \\ []) do
    {limits, opts} = Keyword.pop(opts, :limits, %{"test" => [concurrency: 1]})
    name = {:via, Registry, {__MODULE__.Registry, key}}

    start_supervised!(
      {RateLimiter, name: name, limits: limits, shared: [adapter: adapter] ++ opts}
    )

    name
  end

  defp model(owner, label, answer) do
    %Test{
      script: [
        fn _, params ->
          send(owner, {:provider, label, self(), params.deadline})
          answer.()
        end
      ]
    }
  end

  defp named_model(name, answer) do
    owner = self()

    %NamedModel{
      name: name,
      script: [
        fn _, params ->
          send(owner, {:provider, name, self(), params.deadline})
          answer
        end
      ]
    }
  end

  defp agent(name, model) when is_binary(model), do: agent(name, %Test{label: model})

  defp agent(name, model),
    do: ExAgent.new(model: model, rate_limiter: name, model_settings: [max_tokens: 32])

  defp response(text, usage),
    do:
      Message.new_response([%Message.Part.Text{content: text}],
        finish_reason: :stop,
        usage: usage
      )

  defp ets_store do
    start_supervised!({Store.ETS, name: __MODULE__.Store})
    Store.scoped({Store.ETS, __MODULE__.Store}, "shared-quota")
  end

  defp continuation(store) do
    %{
      store: store,
      id: Run.new_id("quota_test"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "quota-test", "version" => "1"},
      policy: %{"id" => "quota-test", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: codec()
    }
  end

  defp step(id, agent) do
    %{
      id: id,
      agent: agent,
      definition: %{"id" => id, "version" => "1"},
      policy: %{"id" => "quota-test", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      output_ref: %{"id" => "text", "version" => "1"},
      model_codec: codec()
    }
  end

  defp codec do
    %{
      dump: fn model -> {:ok, %{"index" => model.index}} end,
      load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
    }
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, tries - 1)
    end
  end

  defp observe_intent(agent, owner) do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:exagent, :model, :request, :start],
        fn
          _, _, %{agent: ^agent}, _ ->
            send(owner, {:after_intent, self()})

            receive do
              :dispatch -> :ok
            end

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp request(limits, tokens \\ 1),
    do: %{
      id: Run.new_id("attempt"),
      key: "test",
      limits: limits,
      estimated_tokens: tokens,
      ttl_ms: 30_000
    }

  defp receipt(request),
    do:
      rows(
        """
        SELECT estimated_tokens::text, usage_tokens::text, usage_quality, settled
        FROM exagent_quota_attempts WHERE id = $1
        """,
        [request.id]
      )

  defp rows(sql, params), do: @repo.query!(sql, params).rows
end
