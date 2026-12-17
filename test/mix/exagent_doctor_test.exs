defmodule ExAgent.DoctorTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Conversations, Jobs, Mix.Doctor, Server, Store, TestRepo}

  defmodule FixtureRepo do
    def query(sql, params, log: false, telemetry_event: nil), do: query(sql, params)

    def query(sql, params) do
      {observer, response} = Agent.get(__MODULE__, & &1)
      send(observer, {:query, sql, params})
      if params == [], do: response, else: {:ok, %{rows: [[true]]}}
    end
  end

  defp check(report, id), do: Enum.find(report.checks, &(&1.id == id))

  test "warns when host configuration uses provider Files API or stored responses" do
    report = Doctor.report(:exagent, model: "test")
    refute check(report, "model.provider_files_retention")
    refute check(report, "model.provider_responses_retention")

    report = Doctor.report(:exagent, model: "test", files_api: true, stored_responses: true)
    assert %{required: false, status: :warning} = check(report, "model.provider_files_retention")

    assert %{required: false, status: :warning} =
             check(report, "model.provider_responses_retention")

    assert report.status == :ok
  end

  test "reports the catalogue generation date and configurable age warning" do
    report = Doctor.report(:exagent, model: "openai:gpt-4o", catalogue_max_age_days: 0)

    assert %{
             required: false,
             status: status,
             details: %{version: version, generated_at: date, age_days: age, max_age_days: 0}
           } =
             check(report, "model.catalogue")

    assert version == to_string(Application.spec(:llm_db, :vsn))
    assert {:ok, generated, _} = DateTime.from_iso8601(date)
    assert age == Date.diff(Date.utc_today(), DateTime.to_date(generated))
    assert status == if(age > 0, do: :warning, else: :ok)
    assert report.status == :ok

    assert_raise Mix.Error, ~r/nonnegative integer/, fn ->
      Doctor.report(:exagent, catalogue_max_age_days: -1)
    end
  end

  test "reports known Google Developer API redirects without selecting a different model" do
    for {id, replacement} <- [
          {"gemini-2.5-pro", "gemini-3.8-flash"},
          {"gemini-2.5-flash", "gemini-3.5-flash-lite"}
        ] do
      report = Doctor.report(:exagent, model: "google:" <> id)
      state = if Date.before?(Date.utc_today(), ~D[2026-12-01]), do: :scheduled, else: :effective

      assert %{
               status: :warning,
               required: false,
               details: %{
                 provider: :google,
                 model: ^id,
                 replacement: ^replacement,
                 effective_at: "2026-12-01",
                 state: ^state
               }
             } =
               check(report, "model.provider_redirect")
    end

    refute check(
             Doctor.report(:exagent, model: "google_vertex:gemini-2.5-pro"),
             "model.provider_redirect"
           )

    refute check(
             Doctor.report(:exagent, model: "google:gemini-2.5-flash-lite"),
             "model.provider_redirect"
           )
  end

  test "an unlisted model stays unverified without echoing the argument in a running VM" do
    private = "unlisted-private-test-id"

    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        report = Doctor.report(:exagent, model: "openai:" <> private)
        send(self(), {:unlisted, report})
      end)

    refute stderr =~ private
    assert_received {:unlisted, report}
    assert check(report, "model.profile").status == :unverified
    refute check(report, "model.lifecycle")
    refute Jason.encode!(report) =~ private
  end

  for provider <- [:ollama, :lmstudio, :vllm] do
    @provider provider

    test "a #{provider} deployment ID shows Chat tool admission without exposing the ID" do
      private = "private-local-model:8b"
      spec = "#{@provider}:" <> private

      assert ExUnit.CaptureIO.capture_io(:stderr, fn ->
               send(self(), {:local_model, Doctor.report(:exagent, model: spec)})
             end) == ""

      assert_received {:local_model, report}
      refute Jason.encode!(report) =~ private

      assert %{status: :ok, details: details} = check(report, "model.profile")
      assert details.provider == @provider
      assert details.protocol == :chat_tools_v1
      assert details.tools
      assert details.streaming
      refute details.native_output
      assert is_nil(details.catalogue_tools)

      assert %{status: :unverified} = check(report, "model.r1_2")
      if @provider == :ollama, do: assert(%{status: :ok} = check(report, "model.credentials"))
    end
  end

  test "reports the effective retirement of a model whose catalogue status is deprecated" do
    report = Doctor.report(:exagent, model: "openai:babbage-002")
    assert report.status == :ok

    assert %{
             status: :warning,
             required: false,
             details: %{
               provider: :openai,
               model: "babbage-002",
               state: :retired,
               retires_at: "2026-09-28",
               replacement: "gpt-5.4-mini"
             }
           } = check(report, "model.lifecycle")

    # The catalogue explains a retirement even if the requested profile fails admission.
    invalid = Doctor.report(:exagent, model: "openai:babbage-002", profile: :gemini_v1)
    assert check(invalid, "model.profile").status == :missing
    assert check(invalid, "model.lifecycle") == check(report, "model.lifecycle")
  end

  test "reports scheduled retirement from the catalogue" do
    spec = "anthropic:claude-sonnet-4-5"
    report = Doctor.report(:exagent, model: spec)
    {:ok, entry} = LLMDB.model(spec)

    # The expected state follows the catalogue date as the calendar advances.
    assert is_binary(entry.lifecycle[:retires_at])
    state = if LLMDB.Model.retired?(entry), do: :retired, else: :retirement_scheduled

    assert %{
             status: :warning,
             required: false,
             details: %{state: ^state, model: "claude-sonnet-4-5-20250929", retires_at: date}
           } = check(report, "model.lifecycle")

    assert date == entry.lifecycle[:retires_at]
  end

  test "reports the OpenAI EU retirement only for affected service tiers and models" do
    eu = "https://EU.api.openai.com/v1?ignored=private-endpoint"
    day = ~D[2027-01-11]
    state = if Date.before?(Date.utc_today(), day), do: :scheduled, else: :effective

    for {model, tier} <- [
          {"gpt-5.2", :fast},
          {"gpt-5.4", "priority"},
          {"gpt-5.4-mini", :priority}
        ] do
      report =
        Doctor.report(:exagent, model: "openai:" <> model, service_tier: tier, base_url: eu)

      assert %{
               status: :warning,
               required: false,
               details: %{
                 provider: :openai,
                 model: ^model,
                 service_tier: name,
                 data_residency: "eu",
                 effective_at: "2027-01-11",
                 state: ^state
               }
             } = check(report, "model.service_tier_retirement")

      assert name == to_string(tier)
      assert report.status == :ok
      refute Jason.encode!(report) =~ "private-endpoint"
    end

    for {model, tier, endpoint} <- [
          {"openai:gpt-5.4", :priority, "https://api.openai.com/v1"},
          {"openai:gpt-5.4", :priority, "https://eu.api.openai.com.example/v1"},
          {"openai:gpt-5.4", :default, eu},
          {"openai:gpt-5.4-nano", :priority, eu},
          {"anthropic:claude-haiku-5-5", :fast, eu}
        ] do
      report = Doctor.report(:exagent, model: model, service_tier: tier, base_url: endpoint)
      refute check(report, "model.service_tier_retirement")
    end
  end

  test "keeps inline model metadata out of the catalogue warning" do
    spec = %{
      provider: :openai,
      id: "private-inline-test-id",
      lifecycle: %{status: "retired", replacement: "private-replacement"}
    }

    report = Doctor.report(:exagent, model: spec)
    assert check(report, "model.profile").status == :ok
    refute check(report, "model.lifecycle")
    refute Jason.encode!(report) =~ "private-"
  end

  test "detects an installed Jason compiled before Decimal and names the affected CodeMode step" do
    jason = Application.app_dir(:jason, "ebin")
    decoder = Mix.Project.deps_paths()[:jason] |> Path.join("lib/decoder.ex")
    paths = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))

    script = """
    [jason, decoder | paths] = System.argv()
    false = Code.ensure_loaded?(Decimal)
    Code.prepend_path(jason)
    Code.compile_file(decoder)
    Enum.each(paths, &Code.prepend_path/1)
    true = Code.ensure_loaded?(Decimal)
    {:ok, _} = Application.ensure_all_started(:exagent)

    source = ExAgent.Tool.new(name: "lookup", takes_ctx: false, call: fn _ -> %{"id" => 7} end)
    call = struct!(ExAgent.Message.Part.ToolCall,
      tool_name: "run_tool_program", tool_call_id: "program",
      args: %{"calls" => [%{"tool" => "lookup", "args" => %{}}]}
    )
    model = struct!(ExAgent.Models.Test, script: [{:tool_calls, [call]}, "done"])
    mode = ExAgent.Tool.CodeMode.new(tools: ["lookup"])
    agent = ExAgent.new(model: model, tools: [source], capabilities: [mode])
    {:ok, result} = ExAgent.run(agent, "look up")
    [notice] = for message <- result.new_messages,
      %{__struct__: ExAgent.Message.Part.ToolReturn, content: content} <- message.parts, do: content

    IO.puts(Jason.encode!(%{notice: notice, report: ExAgent.Mix.Doctor.report(:exagent, [])}))
    """

    assert {out, 0} =
             System.cmd("elixir", ["-e", script, "--", jason, decoder | paths],
               env: [{"ERL_LIBS", nil}, {"ERL_FLAGS", "+S 2:2"}],
               stderr_to_stdout: true
             )

    %{"notice" => notice, "report" => report} =
      out |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()

    assert notice =~ ~s|Step 1 ("lookup")|
    assert notice =~ "mix deps.compile jason --force"
    assert report["status"] == "missing"

    assert %{"status" => "missing", "action" => action} =
             Enum.find(report["checks"], &(&1["id"] == "json.jason_decimal"))

    assert action =~ "mix deps.compile jason --force"
  end

  test "the current node reports only observed runtime owners and an owned ETS table" do
    start_supervised!({Server, agent: ExAgent.new(model: "test")})
    start_supervised!(Jobs)

    start_supervised!(
      {Conversations, name: __MODULE__.Conversations, server: fn _ -> [] end, partitions: 1}
    )

    report =
      Doctor.report(:doctor_consumer,
        store: Store.scoped(:ets, "doctor"),
        conversations: __MODULE__.Conversations
      )

    for id <- ~w(store.ets runtime.server runtime.jobs runtime.conversations),
        do: assert(check(report, id).status == :ok)

    missing =
      Doctor.report(:exagent,
        store: {Store.ETS, __MODULE__.Absent},
        conversations: __MODULE__.Absent
      )

    assert check(missing, "store.ets").status == :missing
    assert check(missing, "runtime.conversations").status == :missing
  end

  test "SQL Store readiness requires an explicit, private schema read of the configured table" do
    observer = self()
    pid = start_supervised!({Agent, fn -> {observer, {:ok, %{rows: []}}} end})
    # Register this fixture like a SQL Repo supervised under its module name.
    Process.register(pid, FixtureRepo)
    opts = [store: {Store.Postgres, {FixtureRepo, table: "custom_snapshots"}}]
    dry = Doctor.report(:doctor_consumer, opts)
    assert check(dry, "repo.process").status == :ok
    assert check(dry, "store.postgres").status == :unverified
    refute_received {:query, _, _}

    assert check(Doctor.report(:doctor_consumer, [check_store: true] ++ opts), "store.postgres").status ==
             :ok

    assert_received {:query,
                     ~s(SELECT key, data, updated_at, snapshot_revision FROM "custom_snapshots" LIMIT 0),
                     []}

    assert_received {:query, catalog_sql, [~s("custom_snapshots"), _index]}
    assert catalog_sql =~ "pg_catalog.pg_attribute"
    assert catalog_sql =~ "pg_catalog.pg_index"
    refute catalog_sql =~ ~s(FROM "custom_snapshots")
    assert_received {:query, admission_sql, [~s("custom_snapshots"), admission_index]}
    assert admission_sql =~ "admission_expires_at"
    assert admission_sql =~ "pg_catalog.pg_index"
    assert admission_index =~ "exagent_admission_expiry_v5"
    refute admission_sql =~ ~s(FROM "custom_snapshots")
    assert_received {:query, recovery_sql, [~s("custom_snapshots"), recovery_index]}
    assert recovery_sql =~ "pg_catalog.pg_index"
    assert recovery_index =~ "exagent_recovery_v6"
    assert_received {:query, ^recovery_sql, [~s("custom_snapshots"), timer_index]}
    assert timer_index =~ "exagent_timer_v7"
    refute_received {:query, _, _}

    Agent.update(FixtureRepo, fn {owner, _} -> {owner, {:error, "private-test-value"}} end)
    failure = Doctor.report(:doctor_consumer, [check_store: true] ++ opts)
    assert check(failure, "store.postgres").status == :missing
    refute Jason.encode!(failure) =~ "private-test-value"
  end

  @tag :postgres
  test "check-store reports missing migrations on an empty table" do
    table = "doctor_snapshots_#{System.unique_integer([:positive])}"
    opts = [store: {Store.Postgres, {TestRepo, table: table}}, check_store: true]
    [create] = Store.Postgres.migration_sql(:up, version: 1, table: table)
    TestRepo.query!(create)

    on_exit(fn -> drop_store_table(table) end)

    before = Doctor.report(:doctor_consumer, opts)
    assert before.status == :missing
    assert %{status: :missing, action: action} = check(before, "store.postgres")
    assert action =~ "Unified ExAgent migration 1 includes Store SQL 2"

    for sql <- Store.Postgres.migration_sql(:up, version: 2, table: table),
        do: TestRepo.query!(sql)

    assert %{
             status: :missing,
             action: action,
             details: %{reason: :store_migration_required, version: 4, unified_version: 1}
           } = check(Doctor.report(:doctor_consumer, opts), "store.postgres")

    assert action =~ "Apply unified ExAgent migration 1"
    assert action =~ "Store SQL 4"
    assert action =~ "rebuild_run_headers/1"

    for sql <- Store.Postgres.migration_sql(:up, version: 4, table: table),
        do: TestRepo.query!(sql)

    missing_admissions = %{reason: :store_migration_required, version: 5, unified_version: 1}

    assert %{status: :missing, action: action, details: ^missing_admissions} =
             check(Doctor.report(:doctor_consumer, opts), "store.postgres")

    assert action =~ "Apply unified ExAgent migration 1"
    assert action =~ "Store SQL 5"
    key = {System.system_time(:millisecond) + 1_000, String.duplicate("a", 64)}
    config = {TestRepo, table: table}

    assert {:error, {:store_migration_required, 5}} =
             Store.Postgres.turn_admission(config, {"doctor", "chat"}, key, :lookup)

    [columns, expiry_index] = Store.Postgres.migration_sql(:up, version: 5, table: table)
    TestRepo.query!(columns)

    assert %{status: :missing, details: ^missing_admissions} =
             check(Doctor.report(:doctor_consumer, opts), "store.postgres")

    TestRepo.query!(expiry_index)

    assert %{status: :missing, details: %{reason: :store_migration_required, version: 6}} =
             check(Doctor.report(:doctor_consumer, opts), "store.postgres")

    assert :ok = Store.Postgres.migrate(TestRepo, table)
    missing_timers = %{reason: :store_migration_required, version: 7, unified_version: 1}

    assert %{status: :missing, details: ^missing_timers, action: action} =
             check(Doctor.report(:doctor_consumer, opts), "store.postgres")

    assert action =~ "Apply unified ExAgent migration 1"
    assert action =~ "Store SQL 7"

    install_timer_index(table)
    migrated = Doctor.report(:doctor_consumer, opts)
    assert migrated.status == :ok
    assert check(migrated, "store.postgres").status == :ok
  end

  @tag :postgres
  test "Doctor distinguishes missing SQL 4 from an empty run inventory" do
    table = "doctor_sql4_#{System.unique_integer([:positive])}"
    config = {TestRepo, table: table}
    opts = [store: {Store.Postgres, config}, check_run_headers: true]
    [drop_index, drop_column] = Store.Postgres.migration_sql(:down, version: 4, table: table)
    :ok = Store.Postgres.migrate(TestRepo, table)
    on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)

    assert check(Doctor.report(:exagent, opts), "store.run_headers").status == :ok

    for statement <- [drop_index, drop_column] do
      TestRepo.query!(statement)
      report = Doctor.report(:exagent, opts)
      assert check(report, "store.postgres").status == :ok

      assert %{
               status: :missing,
               action: action,
               details: %{reason: :store_migration_required, version: 4, unified_version: 1}
             } = check(report, "store.run_headers")

      assert action =~ "Apply unified ExAgent migration 1"
      assert action =~ "Store SQL 4"

      assert %{
               status: :missing,
               details: %{reason: :store_migration_required, version: 4, unified_version: 1}
             } =
               check(
                 Doctor.report(:exagent, store: {Store.Postgres, config}, check_store: true),
                 "store.postgres"
               )
    end
  end

  @tag :postgres
  test "Doctor explicitly verifies run headers without repairing a missing projection" do
    table = "doctor_run_headers_#{System.unique_integer([:positive])}"
    config = {TestRepo, table: table}
    store = {Store.Postgres, config}
    opts = [store: store, check_run_headers: true]
    :ok = Store.Postgres.migrate(TestRepo, table)
    on_exit(fn -> drop_store_table(table) end)
    install_timer_index(table)

    alias ExAgent.Continuation.Record
    alias ExAgent.Test.ContinuationFixtures, as: Fixture
    {:ok, {:agent, encoded}} = Record.key(Fixture.key())
    {:ok, bytes} = Record.encode(Fixture.ready(), Fixture.key())

    TestRepo.query!("INSERT INTO #{table} (key, data) VALUES ($1, $2)", [
      "agent:" <> encoded,
      bytes
    ])

    normal = Doctor.report(:exagent, store: store, check_store: true)
    assert check(normal, "store.run_headers") == nil
    assert check(normal, "store.postgres").status == :ok

    before = Doctor.report(:exagent, opts)
    {namespace, :agent, id} = Fixture.key()
    details = %{reason: :run_header_missing, namespace: namespace, id: id}

    assert %{status: :missing, action: hint, details: ^details} =
             check(before, "store.run_headers")

    assert hint =~ "Store.Postgres.rebuild_run_headers/1"
    assert [[nil]] = TestRepo.query!("SELECT continuation_header FROM #{table}").rows

    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert check(Doctor.report(:exagent, opts), "store.run_headers").status == :ok

    # A valid-looking stale header must fail verification as well.
    TestRepo.query!(
      "UPDATE #{table} SET continuation_header = replace(continuation_header, 'ready', 'pending')"
    )

    assert check(Doctor.report(:exagent, opts), "store.run_headers").status == :missing

    assert [["pending"]] =
             TestRepo.query!("SELECT continuation_header::json ->> 5 FROM #{table}").rows
  end

  @tag :postgres
  test "check-store requires segment columns and the cascade only when opted in" do
    table = "doctor_segments_#{System.unique_integer([:positive])}"
    opts = [store: {Store.Postgres, {TestRepo, table: table, segments: true}}, check_store: true]
    :ok = Store.Postgres.migrate(TestRepo, table)

    on_exit(fn -> drop_store_table(table) end)
    install_timer_index(table)

    check_store = fn -> check(Doctor.report(:doctor_consumer, opts), "store.postgres") end
    assert %{status: :missing, action: action} = check_store.()
    assert action =~ "Unified ExAgent migration 1 includes Store SQL 3"

    for _ <- 1..2,
        stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: TestRepo.query!(stmt)

    assert %{status: :ok} = check_store.()
    TestRepo.query!("ALTER TABLE #{table} DROP CONSTRAINT #{table}_segment_parent_fkey")
    assert %{status: :missing} = check_store.()
  end

  defp install_timer_index(table) do
    for stmt <- Store.Postgres.migration_sql(:up, version: 7, table: table),
        do: TestRepo.query!(stmt)
  end

  defp drop_store_table(table) do
    for version <- [7, 6, 2, 1],
        stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
        do: TestRepo.query!(stmt)
  end

  @tag :postgres
  test "check-store rejects mistyped segment columns even with a validated cascade" do
    table = "doctor_segment_types_#{System.unique_integer([:positive])}"
    :ok = Store.Postgres.migrate(TestRepo, table)

    on_exit(fn ->
      for version <- [2, 1],
          stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(stmt)
    end)

    TestRepo.query!("""
    ALTER TABLE #{table}
      ADD COLUMN segment_parent text REFERENCES #{table}(key) ON DELETE CASCADE,
      ADD COLUMN segment_refs text,
      ADD COLUMN segment_digest bytea
    """)

    config = {TestRepo, table: table, segments: true}
    opts = [store: {Store.Postgres, config}, check_store: true]
    assert %{status: :missing} = check(Doctor.report(:doctor_consumer, opts), "store.postgres")
  end

  @tag :postgres
  test "migration 3 rejects wrong preexisting segment types before changing the table" do
    for {column, wrong_type} <- [
          {"segment_parent", "character varying"},
          {"segment_refs", "text"},
          {"segment_digest", "text"}
        ] do
      table = "doctor_partial_segments_#{System.unique_integer([:positive])}"
      :ok = Store.Postgres.migrate(TestRepo, table)

      on_exit(fn ->
        for version <- [2, 1],
            stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
            do: TestRepo.query!(stmt)
      end)

      TestRepo.query!("ALTER TABLE #{table} ADD COLUMN #{column} #{wrong_type}")
      [install_columns | _] = Store.Postgres.migration_sql(:up, version: 3, table: table)

      assert {:error, %Postgrex.Error{postgres: %{code: :datatype_mismatch, message: message}}} =
               TestRepo.query(install_columns, [], log: false)

      assert message =~ "Store migration 3"

      assert [[^column, ^wrong_type]] =
               TestRepo.query!(
                 """
                 SELECT attname::text, atttypid::regtype::text FROM pg_catalog.pg_attribute
                 WHERE attrelid = $1::text::regclass AND attname LIKE 'segment_%'
                 """,
                 [table]
               ).rows
    end
  end

  test "mixed MCP pools and incompatible profiles fail the static check" do
    config = [
      name: __MODULE__.Finch,
      pools: %{
        "https://private-test-value" => [protocols: [:http2]],
        default: [protocols: [:http1]]
      }
    ]

    report =
      Doctor.report(:doctor_consumer,
        mcp_finch: config,
        model: "openai:gpt-4o",
        profile: :gemini_v1
      )

    assert report.status == :missing
    assert check(report, "mcp.transport").status == :missing
    assert check(report, "model.profile").status == :missing
    refute Jason.encode!(report) =~ "private-test-value"

    report =
      Doctor.report(:doctor_consumer,
        model: "openai:gpt-4o",
        profile: "text_v1",
        mcp_finch: [name: __MODULE__.Finch]
      )

    assert %{tools: false, streaming: false, protocol: :text_v1} =
             check(report, "model.profile").details

    assert check(report, "mcp.transport").status == :ok
    assert check(report, "mcp.finch").status == :unverified
  end
end

defmodule ExAgent.DoctorConsumerTest do
  use ExUnit.Case, async: true

  setup_all do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    consumer = Path.join(System.tmp_dir!(), "exagent-doctor-" <> suffix)
    File.mkdir!(consumer)
    on_exit(fn -> File.rm_rf!(consumer) end)

    fixture = Path.expand("../support/doctor_consumer", __DIR__)
    File.cp_r!(fixture, consumer)
    source = Path.join(consumer, "lib/doctor_consumer.ex")
    File.rename!(source <> "s", source)

    assert {_, 0} = mix(["compile", "--no-deps-check", "--no-listeners"], consumer)
    %{consumer: consumer}
  end

  test "compiled consumer CLI emits standalone JSON without starting apps or exposing credentials",
       %{consumer: consumer} do
    {out, 0} =
      mix(
        [
          "exagent.doctor",
          "--model",
          "openai:gpt-6-luna",
          "--catalogue-max-age-days",
          "5",
          "--json"
        ],
        consumer
      )

    refute out =~ "private-test-value"
    %{"schema_version" => 1, "status" => "ok", "checks" => checks} = Jason.decode!(out)
    rows = Map.new(checks, &{&1["id"], &1})

    assert %{
             "status" => "ok",
             "details" => %{
               "provider" => "openai",
               "tools" => true,
               "protocol" => "openai_responses_v1"
             }
           } = rows["model.profile"]

    assert rows["model.r1_2"]["status"] == "unverified"
    assert rows["model.credentials"]["status"] == "ok"
    assert rows["model.catalogue"]["details"]["max_age_days"] == 5
    refute rows["model.lifecycle"]
    assert rows["req_llm.finch.configuration"]["status"] == "ok"
    assert rows["req_llm.finch.runtime"]["status"] == "unverified"
    assert rows["json.jason_decimal"]["status"] == "ok"

    assert %{"status" => "unverified", "details" => %{"module" => "DoctorConsumer.Repo"}} =
             rows["repo.process"]

    assert rows["store.postgres"]["status"] == "unverified"

    for pkg <- ~w(ecto plug telemetry_metrics opentelemetry_api opentelemetry igniter) do
      assert %{"required" => false} = rows["dependency." <> pkg]
    end

    assert Enum.all?(checks, &(is_binary(&1["action"]) and &1["action"] != ""))
  end

  test "CLI shows credential and qualification actions followed by a text summary",
       %{consumer: consumer} do
    {out, 0} = mix(["exagent.doctor", "--model", "openai:gpt-4o"], consumer, nil)

    assert out =~
             "[unverified] model.credentials  Set OPENAI_API_KEY or pass api_key: to the adapter."

    assert out =~ "[unverified] model.r1_2  Run mix exagent.qualify --model <spec>"

    lines = String.split(out, "\n", trim: true)
    missing = Enum.count(lines, &String.starts_with?(&1, "[missing] "))
    unverified = Enum.count(lines, &String.starts_with?(&1, "[unverified] "))

    assert List.last(lines) == "ExAgent doctor: ok (#{missing} missing, #{unverified} unverified)"
  end

  test "CLI reports the scheduled retirement for the consumer's configured model",
       %{consumer: consumer} do
    {out, 0} = mix(["exagent.doctor", "--json"], consumer)
    assert %{"schema_version" => 1, "status" => "ok", "checks" => checks} = Jason.decode!(out)

    assert %{
             "status" => "warning",
             "required" => false,
             "details" => %{
               "state" => "retirement_scheduled",
               "model" => "doctor-dated-model",
               "retires_at" => "2999-01-01",
               "replacement" => "gpt-4o"
             }
           } = Enum.find(checks, &(&1["id"] == "model.lifecycle"))
  end

  test "CLI renders the resolved retired model in text", %{consumer: consumer} do
    {out, 0} = mix(["exagent.doctor", "--model", "anthropic:claude-3-5-haiku-latest"], consumer)
    assert out =~ "[warning] model.lifecycle"
    assert out =~ "claude-3-5-haiku-20241022"
    assert out =~ ~s("state":"retired")
  end

  for {id, state} <- [
        {"doctor-invalid-retirement", "invalid_retirement_date"},
        {"doctor-deprecated", "deprecated"}
      ] do
    test "CLI reports #{state} in JSON and text", %{consumer: consumer} do
      model = "openai:" <> unquote(id)
      state = unquote(state)
      {json, 0} = mix(["exagent.doctor", "--model", model, "--json"], consumer)
      assert %{"status" => "ok", "checks" => checks} = Jason.decode!(json)

      assert %{
               "status" => "warning",
               "required" => false,
               "details" => %{"state" => ^state, "retires_at" => nil}
             } = Enum.find(checks, &(&1["id"] == "model.lifecycle"))

      {out, 0} = mix(["exagent.doctor", "--model", model], consumer)
      assert out =~ "[warning] model.lifecycle"
      assert out =~ ~s("state":"#{state}")
    end
  end

  test "CLI returns standalone failure JSON for missing quota without echoing credentials",
       %{consumer: consumer} do
    {out, status} =
      mix(
        [
          "exagent.doctor",
          "--model",
          "openai:gpt-4o",
          "--profile",
          "private-test-value",
          "--check-quota",
          "--json"
        ],
        consumer
      )

    assert status != 0
    refute out =~ "private-test-value"
    [json | _stderr] = String.split(out, "\n")
    assert %{"status" => "missing", "checks" => checks} = Jason.decode!(json)

    assert %{"status" => "missing", "action" => action} =
             Enum.find(checks, &(&1["id"] == "quota.postgres"))

    assert action =~ ":quota_repo"
  end

  defp mix(args, consumer, openai_key \\ "private-test-value") do
    build = Path.expand(Mix.Project.build_path())

    System.cmd(
      System.find_executable("elixir"),
      ["-pa", Path.join(build, "lib/*/ebin"), "-S", "mix" | args],
      cd: consumer,
      stderr_to_stdout: true,
      env: [
        {"MIX_BUILD_PATH", nil},
        {"EXAGENT_DOCTOR_TEST_PROJECT", File.cwd!()},
        {"OPENAI_API_KEY", openai_key},
        {"ERL_FLAGS", "+S 2:2"}
      ]
    )
  end
end
