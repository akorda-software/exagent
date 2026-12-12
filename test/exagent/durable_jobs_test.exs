defmodule ExAgent.DurableJobsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Catalog,
    Continuation,
    Jobs,
    Jobs.Durable,
    Jobs.Job,
    Message,
    Permissions,
    RateLimiter,
    Retention,
    RunError,
    Server,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Jobs.Durable.{Schema, Storage}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Fallback
  alias ExAgent.RateLimiter.Postgres, as: QuotaPostgres
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Test.NamedModel
  alias ExAgent.UsageLimits.Budget
  @prefix "exagent_oban_test"
  @oban __MODULE__.Oban
  @limiter __MODULE__.Quota
  @ref %{"id" => "extract", "version" => "1"}

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: "exagent_oban_test")
  end

  defmodule OtherRepo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule ClockRepo do
    def get_dynamic_repo, do: __MODULE__
    defdelegate transact(fun), to: TestRepo

    def query(sql, params, opts) do
      now = Process.get(__MODULE__)

      TestRepo.query(
        String.replace(sql, "clock_timestamp()", "to_timestamp(#{now}/1000.0)"),
        params,
        opts
      )
    end
  end

  defmodule SpendProbe do
    @behaviour ExAgent.UsageLimits.Budget.Adapter

    @impl true
    def reserve({renewed, wait}, _request, _timeout) do
      if :atomics.get(renewed, 1) == 0, do: {:deny, wait}, else: :ok
    end

    def reserve(renewed, _request, _timeout) do
      if :atomics.get(renewed, 1) == 0, do: {:deny, 3_500}, else: :ok
    end

    @impl true
    def settle(_renewed, _id, _amount, _timeout), do: :ok
  end

  defmodule ObserveRun do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def after_run(cap, terminal) do
      send(cap.owner, {:job_terminal, terminal})
      :ok
    end
  end

  defmodule RequestPreparation do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_model_request(cap, request, _ctx) do
      send(cap.owner, :prepared_request)
      {:ok, request}
    end
  end

  defmodule Worker do
    use ExAgent.Jobs.Durable,
      queue: :exagent_durable_test,
      max_attempts: 5,
      unique: [period: 60]

    @impl ExAgent.Jobs.Durable
    def resolve(ns, ref) do
      host = Agent.get(ExAgent.DurableJobsTest.Host, &Map.fetch!(&1, ns))
      %{owner: owner, mode: mode} = host
      send(owner, :resolved)
      call = %ToolCall{tool_name: "count", tool_call_id: "call-1", args: %{}}

      tool =
        Tool.new(
          name: "count",
          takes_ctx: false,
          requires_deferral: mode == :timer,
          parameters_json_schema: %{"type" => "object", "properties" => %{}},
          result_schema: if(mode == :schema_tool, do: %{"type" => "integer"}),
          call: fn _ ->
            send(owner, :effect)
            if mode == :hold, do: receive(do: (:release_tool -> :ok))

            case mode do
              :unknown -> {:unknown, :lost_ack}
              :defer -> {:defer, %{"task_id" => "external-job"}}
              :timer -> {:defer, %{}, kind: :timer, wake_at: host.wake_at}
              :schema_tool -> "private durable value"
              _ -> "confirmed"
            end
          end
        )

      script =
        case mode do
          mode
          when mode in [
                 :quota,
                 :quota_deadline,
                 :quota_preparation,
                 :quota_instructions,
                 :spend_budget,
                 :elapsed_deadline
               ] ->
            [
              fn _, _ ->
                send(owner, :model_effect)
                "done"
              end
            ]

          :hold_model ->
            [
              fn _, _ ->
                send(owner, :model_effect)
                receive(do: (:release_model -> "done"))
              end
            ]

          :incomplete_terminal ->
            usage = %Usage{input_tokens: 7, output_tokens: nil}
            [Message.new_response([call], finish_reason: :cancelled, usage: usage)]

          :accounting ->
            [
              Message.new_response([%Message.Part.Text{content: "priced"}],
                finish_reason: :stop,
                usage: %Usage{input_tokens: 2, output_tokens: 3}
              )
            ]

          _ ->
            [{:tool_calls, [call]}, "done"]
        end

      capabilities =
        case mode do
          :incomplete_terminal -> [%ObserveRun{owner: owner}]
          :quota_preparation -> [%RequestPreparation{owner: owner}]
          _ -> []
        end

      model =
        if mode == :quota_fallback do
          candidates =
            for name <- ~w(primary backup) do
              %NamedModel{
                name: name,
                script: [
                  fn _, _ ->
                    send(owner, {:model_effect, name})
                    "done"
                  end
                ]
              }
            end

          Fallback.new(models: candidates, fallback_on_quota_denial: true)
        else
          %ExAgent.Models.Test{script: script}
        end

      instructions =
        if mode == :quota_instructions do
          fn _ ->
            send(owner, :prepared_instructions)
            "private dynamic instructions"
          end
        end

      agent =
        ExAgent.new(
          model: model,
          tools: [tool],
          rate_limiter: host[:limiter],
          spend_budget: host[:spend_budget],
          instructions: instructions,
          capabilities: capabilities
        )

      codec = %{
        dump: fn
          _ when mode == :crash_initial_dump ->
            send(owner, {:initial_dump, self()})
            Process.exit(self(), :kill)

          %Fallback{models: models} ->
            {:ok, %{"indices" => Enum.map(models, & &1.index)}}

          m ->
            {:ok, %{"index" => m.index}}
        end,
        load: fn
          %Fallback{models: models} = group, %{"indices" => indices} ->
            {:ok, %{group | models: Enum.zip_with(models, indices, &%{&1 | index: &2})}}

          m, %{"index" => n} ->
            {:ok, %{m | index: n}}
        end
      }

      opts =
        case mode do
          :approve ->
            [permissions: Permissions.new!(default: :ask)]

          :deadline ->
            [
              permissions: Permissions.new!(default: :ask),
              deadline: System.monotonic_time(:millisecond) + 1_500
            ]

          :callback ->
            [approve: fn _ -> :approve end]

          :accounting ->
            [estimate_cost: fn usage -> usage.input_tokens + usage.output_tokens end]

          :quota_deadline ->
            [deadline: System.monotonic_time(:millisecond) + 1_500]

          :elapsed_deadline ->
            [deadline: System.monotonic_time(:millisecond) - 1]

          _ ->
            []
        end

      if mode in [:tool, :schema_tool, :callback],
        do: Durable.tool(ref, tool, ref, opts),
        else:
          {:ok, agent, %{definition: ref, policy: ref, model_ref: ref, model_codec: codec}, opts}
    end

    @impl ExAgent.Jobs.Durable
    def server(ns, _id), do: Agent.get(ExAgent.DurableJobsTest.Host, &Map.fetch!(&1, ns).server)
  end

  defmodule WorkerUniqueByModule do
    use ExAgent.Jobs.Durable, queue: :exagent_durable_test, unique: [fields: [:worker]]
    @impl ExAgent.Jobs.Durable
    defdelegate resolve(ns, ref), to: ExAgent.DurableJobsTest.Worker
  end

  defmodule CatalogWorker do
    use ExAgent.Jobs.Durable, queue: :exagent_durable_test, catalog: &catalog/1

    defp catalog(namespace) do
      Agent.get(ExAgent.DurableJobsTest.Host, &Map.fetch!(&1[namespace], :catalog))
    end

    @impl ExAgent.Jobs.Durable
    def delivery_queue(_namespace, %{"version" => "2"}), do: :version_two
    def delivery_queue(_namespace, _ref), do: :exagent_durable_test
  end

  test "IDs carry a fixed deadline and reject invalid TTLs before IO" do
    for n <- [-1, 0, nil, 4_294_967_296],
        do: assert_raise(ArgumentError, fn -> Durable.new_id(n) end)

    id = Durable.new_id()
    refute id == Durable.new_id()
    assert {:error, :invalid_record_key} = Durable.status(nil, "bad")
    assert {:error, :invalid_record_key} = Durable.wait(nil, "bad", 1)
    assert {:error, :invalid_record_key} = Durable.wake(nil, "job_bad")
  end

  test "both job tool sets express the wait cap in model-facing seconds" do
    for module <- [ExAgent.Jobs, Durable] do
      [status, wait | _] = module.tools(nil, max_wait_seconds: 2)
      assert {status.name, wait.name} == {"job_status", "wait_job"}
      assert wait.timeout == 7_000
      assert wait.parameters_json_schema["properties"]["seconds"]["maximum"] == 2
      assert_raise ArgumentError, fn -> module.tools(nil, max_wait: 2) end
    end
  end

  test "both job backends reject invalid wait budgets before resolving the store or job" do
    for backend <- [Jobs, Durable], ms <- [0, -1, 1.0, nil, :infinity, 4_294_962_296] do
      assert_raise ArgumentError, fn -> backend.wait(nil, "bad", ms) end
    end
  end

  describe "PostgreSQL delivery" do
    @describetag :postgres
    setup do
      TestRepo.query!("CREATE SCHEMA IF NOT EXISTS exagent_oban_test")
      Ecto.Migrator.up(TestRepo, 1, Migration, prefix: @prefix, log: false)
      TestRepo.query!(Durable.migration_sql())
      ns = "tenant-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      owner = self()

      server =
        start_supervised!(
          {Server,
           agent:
             ExAgent.new(
               model: %ExAgent.Models.Test{
                 script: [
                   fn messages, _ ->
                     send(owner, {:notice, List.last(messages).parts})
                     send(owner, :notified)
                     "ack"
                   end
                 ]
               }
             )}
        )

      start_supervised!(%{
        id: :host,
        start: {Agent, :start_link, [fn -> %{} end, [name: __MODULE__.Host]]}
      })

      Agent.update(__MODULE__.Host, &Map.put(&1, ns, %{owner: owner, mode: :ok, server: server}))
      oban_opts = [name: @oban, repo: TestRepo, prefix: @prefix, testing: :manual]
      start_supervised!({Oban, oban_opts}, id: @oban)
      h = Durable.new(Worker, ns, oban: @oban)

      on_exit(fn ->
        TestRepo.query!("DELETE FROM exagent_oban_test.oban_jobs WHERE args->>'namespace' = $1", [
          ns
        ])

        clean_receipts(h)
      end)

      %{h: h, ns: ns, oban_opts: oban_opts}
    end

    test "a durable Job uses the exact saved definition from its worker's catalogue", c do
      owner = self()
      refs = [@ref, %{@ref | "version" => "2"}]

      entries =
        for %{"version" => version} = ref <- refs do
          model = %ExAgent.Models.Test{
            script: [
              fn _, _ ->
                send(owner, {:catalog_job, version})
                "job #{version}"
              end
            ]
          }

          agent = ExAgent.new(model: model)

          codec = %{
            dump: fn model -> {:ok, %{"index" => model.index}} end,
            load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
          }

          {ref, agent, %{definition: ref, policy: ref, model_ref: ref, model_codec: codec}}
        end

      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :catalog], Catalog.new(entries)))
      handle = Durable.new(CatalogWorker, c.ns, oban: @oban)
      on_exit(fn -> clean_receipts(handle) end)

      perform_catalog = fn id ->
        CatalogWorker.perform(%Oban.Job{
          conf: Oban.config(@oban),
          args: %{"namespace" => c.ns, "job_id" => id}
        })
      end

      for %{"version" => version} = ref <- refs do
        id = Durable.new_id()
        assert {:ok, ^id} = Durable.start(handle, id, ref, "run")
        assert :ok = perform_catalog.(id)
        assert_received {:catalog_job, ^version}
        assert {:ok, %{status: :succeeded}} = Durable.status(handle, id)
      end

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(handle, id, %{@ref | "version" => "3"}, "run")
      assert {:snooze, 15} = perform_catalog.(id)

      assert {:ok,
              %{
                status: :queued,
                error: "definition_unavailable",
                diagnostic: %{type: "definition_unavailable"}
              }} = Durable.status(handle, id)

      refute_received {:catalog_job, _}

      assert {:ok, receipt} =
               ExAgent.Retention.erase(Store.scoped(:ets, c.ns), "chat",
                 jobs: [{{Durable, handle}, id}]
               )

      assert %{jobs: [:deleted], tombstone: :sealed} = Map.new(receipt)

      assert {:cancel, :subject_erased} = perform_catalog.(id)

      assert %{rows: [[nil]]} =
               TestRepo.query!(
                 "SELECT delivery_diagnostic FROM exagent_jobs WHERE scope = $1 AND id = $2",
                 [handle.scope, id]
               )
    end

    test "Doctor and admission distinguish an absent or incompatible Jobs table", c do
      alias ExAgent.Mix.Doctor

      check = fn ->
        Doctor.report(:exagent, jobs_repo: TestRepo, check_jobs: true).checks
        |> Enum.find(&(&1.id == "jobs.durable"))
      end

      assert %{status: :ok} = check.()

      for {ddl, reason} <- [
            {"ALTER TABLE exagent_jobs RENAME TO exagent_jobs_hidden",
             :missing_exagent_jobs_table},
            {"ALTER TABLE exagent_jobs RENAME COLUMN phase TO old_phase",
             :jobs_migration_required},
            {"DROP INDEX exagent_jobs_scope_nonce", :jobs_migration_required},
            {"DROP INDEX exagent_jobs_retired_expiry", :jobs_migration_required},
            {"ALTER TABLE exagent_jobs DROP CONSTRAINT exagent_jobs_pkey",
             :jobs_migration_required},
            {"ALTER TABLE exagent_jobs ALTER COLUMN expires_at TYPE numeric",
             :jobs_migration_required},
            {"ALTER TABLE exagent_jobs ALTER COLUMN notice DROP DEFAULT",
             :jobs_migration_required},
            {"ALTER TABLE exagent_jobs DROP COLUMN result_export", :jobs_migration_required}
          ] do
        TestRepo.transaction(fn ->
          TestRepo.query!(ddl)
          assert %{status: :missing, details: %{reason: ^reason}, action: action} = check.()
          assert action =~ "unified ExAgent migration 1"
          assert {:error, ^reason} = Durable.start(c.h, Durable.new_id(), @ref, "go")

          assert {:ok, %{rows: [[0]]}} =
                   TestRepo.query(
                     "SELECT count(*) FROM #{@prefix}.oban_jobs WHERE args->>'namespace' = $1",
                     [
                       c.ns
                     ]
                   )

          TestRepo.rollback(:restore_schema)
        end)

        assert %{status: :ok} = check.()
      end
    end

    test "terminal accounting and logical telemetry identify the durable Job's tenant", c do
      owner = self()
      id = Durable.new_id()
      mode(c, :accounting)
      metadata_id = {:job_accounting, id}
      events = [[:exagent, :run, :stop], [:exagent, :model, :request, :stop]]

      :ok =
        :telemetry.attach_many(
          metadata_id,
          events,
          fn event, _, metadata, _ ->
            if metadata.namespace == c.ns, do: send(owner, {event, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(metadata_id) end)

      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "read")

      assert {:ok, %Job{status: :queued, usage: nil, cost_status: :unknown}} =
               Durable.status(c.h, id)

      assert %{success: 1} = drain()

      assert {:ok,
              %Job{
                status: :succeeded,
                usage_status: :complete,
                usage: %Usage{
                  input_tokens: 2,
                  output_tokens: 3,
                  accounting: %{"quality" => "reported"}
                },
                cost_status: :known,
                cost_cents: 5
              }} = Durable.wait(c.h, id, 1_000)

      [status | _] = Durable.tools(c.h)

      assert %{"cost_status" => "known", "cost_cents" => 5, "usage_status" => "complete"} =
               status.call.(%{"job_id" => id})

      assert_receive {[:exagent, :run, :stop], %{namespace: namespace, status: :succeeded}}
      assert namespace == c.ns

      assert_receive {[:exagent, :model, :request, :stop],
                      %{namespace: ^namespace, cost_cents: 5}}
    end

    test "Oban defers a shared quota refusal across wakes and resumes the same initial claim",
         c do
      mode(c, :quota)
      quota = shared_quota(c, concurrency: 1)
      occupied = occupy(quota, 3_500)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input", active_time_limit_ms: 1_500)
      assert %{snoozed: 1, success: 0} = drain()

      store = Durable.store(c.h)

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      progress = record["execution"]["progress"]
      assert %{"retry_at" => retry_at, "wait_ms" => wait} = progress["job_refusal"]
      assert wait > 1_500
      assert retry_at == record["updated_at"] + wait
      assert progress["active_budget"]["remaining_ms"] in 1..1_500
      assert is_nil(progress["active_budget"]["reserved_ms"])
      error = "rate_limited (#{wait} ms)"
      wake_at = DateTime.from_unix!(retry_at, :millisecond)

      assert {:ok,
              %{
                status: :ready,
                error: ^error,
                diagnostic: %{type: "rate_limited", wait_ms: ^wait},
                retry_at: ^wake_at
              }} = Durable.status(c.h, id)

      assert [["scheduled", 0, scheduled, %{"snoozed" => 1}]] =
               TestRepo.query!(
                 "SELECT state, attempt, scheduled_at, meta FROM exagent_oban_test.oban_jobs
                  WHERE args->>'job_id' = $1",
                 [id]
               ).rows

      assert NaiveDateTime.diff(scheduled, ~N[1970-01-01 00:00:00], :millisecond) >= retry_at
      assert_received :resolved
      refute_received :model_effect

      assert :ok = QuotaPostgres.settle(quota, occupied.key, occupied.id, :unused, 1_000)
      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{snoozed: 1, success: 0} = drain()
      assert {:ok, %{record: ^record}} = Continuation.get(store, id, diagnostics: true)
      refute_received :resolved
      refute_received :model_effect

      wait_until(retry_at)
      assert %{success: 2, snoozed: 0} = drain(with_scheduled: true)

      assert {:ok,
              %{status: :succeeded, error: nil, diagnostic: nil, retry_at: nil, result: "done"}} =
               Durable.status(c.h, id)

      assert {:ok, %{status: :completed, effects: [%{kind: :model, state: :confirmed}]}} =
               Continuation.get(store, id)

      assert_received :model_effect
      refute_received :model_effect
    end

    test "Oban defers a spend refusal until renewal and dispatches the same initial job once",
         c do
      renewed = :atomics.new(1, [])
      budget = Budget.new(adapter: {SpendProbe, renewed}, reservation_cents: 0.0001)

      Agent.update(__MODULE__.Host, fn host ->
        update_in(host, [c.ns], &Map.merge(&1, %{mode: :spend_budget, spend_budget: budget}))
      end)

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input", active_time_limit_ms: 2_500)
      assert %{snoozed: 1, success: 0} = drain()
      store = Durable.store(c.h)

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      assert %{"reason" => "spend_budget_exceeded", "wait_ms" => 3_500, "retry_at" => at} =
               get_in(record, ~w(execution progress job_refusal))

      assert at == record["updated_at"] + 3_500
      retry_at = DateTime.from_unix!(at, :millisecond)

      assert {:ok,
              %Job{
                status: :ready,
                retry_at: ^retry_at,
                diagnostic: %{type: "usage_limit_exceeded", limit: "budget_cents", wait_ms: 3_500}
              }} = Durable.status(c.h, id)

      assert_received :resolved
      refute_received :model_effect
      :atomics.put(renewed, 1, 1)

      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{snoozed: 1, success: 0} = drain()
      assert {:ok, %{record: ^record}} = Continuation.get(store, id, diagnostics: true)
      refute_received :resolved
      refute_received :model_effect

      wait_until(at)
      assert %{success: 2, snoozed: 0} = drain(with_scheduled: true)

      assert {:ok, %Job{status: :succeeded, result: "done", retry_at: nil}} =
               Durable.status(c.h, id)

      assert_received :model_effect
      refute_received :model_effect
    end

    test "an unknown spend wait self-schedules at the effect-free boundary", c do
      renewed = :atomics.new(1, [])
      budget = Budget.new(adapter: {SpendProbe, {renewed, :unknown}}, reservation_cents: 0.0001)

      Agent.update(__MODULE__.Host, fn host ->
        update_in(host, [c.ns], &Map.merge(&1, %{mode: :spend_budget, spend_budget: budget}))
      end)

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert %{snoozed: 1, success: 0} = drain()
      store = Durable.store(c.h)

      assert {:ok,
              %Job{
                status: :ready,
                retry_at: %DateTime{} = retry_at,
                diagnostic: %{
                  type: "usage_limit_exceeded",
                  limit: "budget_cents",
                  wait_ms: :unknown
                }
              }} = Durable.status(c.h, id)

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      assert DateTime.to_unix(retry_at, :millisecond) == record["updated_at"] + 5_000
      refute_received :model_effect

      :atomics.put(renewed, 1, 1)
      wait_until(DateTime.to_unix(retry_at, :millisecond))
      assert %{success: 1, snoozed: 0} = drain(with_scheduled: true)

      assert {:ok, %Job{status: :succeeded, result: "done", retry_at: nil}} =
               Durable.status(c.h, id)

      assert_received :model_effect
      refute_received :model_effect
    end

    test "Oban defers all Fallback leaves to the earliest shared retry and dispatches once", c do
      mode(c, :quota_fallback)
      primary = {"test", "primary"}
      backup = {"test", "backup"}
      limits = %{primary => [concurrency: 1], backup => [concurrency: 1]}
      quota = shared_quota(c, limits)
      primary_hold = occupy(quota, 15_000, primary)
      backup_hold = occupy(quota, 3_500, backup)

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input", active_time_limit_ms: 1_500)
      assert %{snoozed: 1, success: 0} = drain()

      store = Durable.store(c.h)

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      assert %{"retry_at" => retry_at, "wait_ms" => wait} =
               get_in(record, ~w(execution progress job_refusal))

      assert wait in 1..3_500
      assert retry_at == record["updated_at"] + wait
      assert {:ok, %Job{status: :ready, error: "rate_limited (" <> _}} = Durable.status(c.h, id)
      refute_received {:model_effect, _}
      assert_received :resolved

      assert :ok = QuotaPostgres.settle(quota, backup, backup_hold.id, :unused, 1_000)
      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{snoozed: 1, success: 0} = drain()
      assert {:ok, %{record: ^record}} = Continuation.get(store, id, diagnostics: true)
      refute_received :resolved
      refute_received {:model_effect, _}

      wait_until(retry_at)
      assert %{success: 2, snoozed: 0} = drain(with_scheduled: true)
      assert {:ok, %Job{status: :succeeded, result: "done"}} = Durable.status(c.h, id)

      assert {:ok, %{status: :completed, effects: [%{kind: :model, state: :confirmed}]}} =
               Continuation.get(store, id)

      assert_received {:model_effect, "backup"}
      refute_received {:model_effect, _}
      assert :ok = QuotaPostgres.settle(quota, primary, primary_hold.id, :unused, 1_000)
    end

    test "a shared quota wait stops at the earlier C7 deadline and expires without models", c do
      mode(c, :quota_deadline)
      quota = shared_quota(c, concurrency: 1)
      occupied = occupy(quota, 60_000)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert %{snoozed: 1} = drain()

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(Durable.store(c.h), id, diagnostics: true)

      deadline = record["execution"]["deadline_at"]

      assert %{"retry_at" => ^deadline, "wait_ms" => wait} =
               get_in(record, ~w(execution progress job_refusal))

      assert wait > 1_500
      assert_received :resolved
      assert :ok = QuotaPostgres.settle(quota, occupied.key, occupied.id, :unused, 1_000)
      wait_until(deadline)

      assert {:ok, %{status: :expiry_due}} = Durable.status(c.h, id)
      assert %{snoozed: 1, success: 0} = drain(with_scheduled: true)
      assert %{snoozed: 0, success: 1} = drain(with_scheduled: true)
      error = "deadline_exceeded (rate_limited (#{wait} ms))"
      assert {:ok, %Job{status: :expired, error: ^error}} = Durable.status(c.h, id)
      assert {:ok, %{status: :expired, effects: []}} = Continuation.get(Durable.store(c.h), id)
      refute_received :resolved
      refute_received :model_effect
    end

    test "local impossible quota waits until ID expiry without claiming again", c do
      mode(c, :quota)
      start_quota(c, limits: %{"test" => [tpm: 1]})
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert %{snoozed: 1} = drain()

      assert {:ok, %Job{status: :ready, error: "rate_limited (infinity)"}} =
               Durable.status(c.h, id)

      assert {:ok, %{status: :ready, effects: [], record: record}} =
               Continuation.get(Durable.store(c.h), id, diagnostics: true)

      assert get_in(record, ~w(execution progress job_refusal retry_at)) ==
               record["execution"]["expires_at"]

      refute_received :model_effect
    end

    test "local quota queue deadline expires the effect-free first attempt", c do
      mode(c, :quota_deadline)
      limiter = start_quota(c, limits: %{"test" => [concurrency: 1]})
      assert {:ok, permit} = RateLimiter.reserve(limiter, {"test", "test"}, 0, 0, nil)
      assert :ok = RateLimiter.dispatch(permit)
      assert :ok = RateLimiter.started(permit)

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert %{success: 1, snoozed: 0} = drain()

      assert {:ok, %Job{status: :expired, error: "deadline_exceeded"}} = Durable.status(c.h, id)
      assert {:ok, %{status: :expired, effects: []}} = Continuation.get(Durable.store(c.h), id)
      refute_received :model_effect
      RateLimiter.release(permit)
    end

    test "an immediate local refusal without a delay keeps the claim for recovery", c do
      mode(c, :quota_fallback)
      limiter = start_quota(c, limits: %{"test" => [concurrency: 1]})
      assert {:ok, permit} = RateLimiter.reserve(limiter, {"test", "test"}, 0, 0, nil)
      assert :ok = RateLimiter.dispatch(permit)
      assert :ok = RateLimiter.started(permit)

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      perform(c, id)

      store = Durable.store(c.h)

      assert {:ok, %{status: :claimed, effects: [], record: saved}} =
               Continuation.get(store, id, diagnostics: true)

      assert %{"retry_at" => nil, "wait_ms" => "unknown"} =
               get_in(saved, ~w(execution progress job_refusal))

      perform(c, id)

      assert {:ok, %{status: :claimed, effects: [], record: ^saved}} =
               Continuation.get(store, id, diagnostics: true)

      refute_received {:model_effect, _}
      RateLimiter.release(permit)
    end

    test "a deadline that expires before C7 creation closes the unstarted job", c do
      mode(c, :elapsed_deadline)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert %{success: 1, snoozed: 0} = drain()

      assert {:ok, %Job{status: :expired, error: "deadline_exceeded"}} = Durable.status(c.h, id)
      assert {:error, :not_found} = Continuation.get(Durable.store(c.h), id)
      refute_received :model_effect
    end

    test "a refused job with a request hook retains its claim for host recovery", c do
      mode(c, :quota_preparation)
      start_quota(c, limits: %{"test" => [tpm: 1]})
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert :ok = perform(c, id)

      assert {:ok, %{status: :claimed, effects: []}} = Continuation.get(Durable.store(c.h), id)
      assert :ok = perform(c, id)
      assert_received :prepared_request
      refute_received :prepared_request
      refute_received :model_effect
    end

    test "a missing quota schema keeps the claim with an operator diagnostic and no snooze", c do
      mode(c, :quota_instructions)
      schema = "job_quota_#{System.unique_integer([:positive])}"
      TestRepo.query!("CREATE SCHEMA #{schema}")
      on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

      start_supervised!(
        {OtherRepo,
         [parameters: [search_path: schema]] ++ Application.fetch_env!(:exagent, TestRepo)}
      )

      quota = QuotaPostgres.new(OtherRepo, scope: c.ns)
      start_quota(c, limits: %{"test" => [rpm: 1]}, shared: [adapter: {QuotaPostgres, quota}])

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input", lease_ms: 3_000)
      assert %{success: 1, snoozed: 0} = drain()
      assert_received :resolved
      assert_received :prepared_instructions
      refute_received :model_effect

      store = Durable.store(c.h)

      assert {:ok, %{status: :claimed, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      diagnostic = %{type: "rate_limiter_migration_required", version: 1}
      error = "rate_limiter_migration_required (version 1), host recovery required"

      assert {:ok, %{status: :running, diagnostic: ^diagnostic, retry_at: nil, error: ^error}} =
               Durable.status(c.h, id)

      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1, snoozed: 0} = drain()
      assert {:ok, %{record: ^record}} = Continuation.get(store, id, diagnostics: true)
      refute_received :resolved
      refute_received :prepared_instructions
      refute_received :model_effect

      wait_until(record["execution"]["lease_until"])

      assert {:ok, %{status: :recovery_required, diagnostic: ^diagnostic, retry_at: nil}} =
               Durable.wait(c.h, id, 1_000)

      for sql <- QuotaPostgres.migration_sql(:up, version: 1), do: OtherRepo.query!(sql)

      assert {:ok, %{status: :ready}} =
               Continuation.recover(store, id,
                 record_id: record["record_id"],
                 revision: record["revision"],
                 operation_id: "recover-quota-schema",
                 actor: :host,
                 authorize: fn :host, :recover, _ -> {:ok, "operator"} end
               )

      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1, snoozed: 0} = drain()

      assert {:ok, %{status: :succeeded, diagnostic: nil, retry_at: nil}} =
               Durable.status(c.h, id)

      assert_received :prepared_instructions
      assert_received :model_effect
      refute_received :model_effect
    end

    test "a quota refusal with dynamic instructions records a bounded recovery diagnostic", c do
      mode(c, :quota_instructions)
      shared_quota(c, tpm: 1)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "private job input", lease_ms: 1_000)
      assert :ok = perform(c, id)
      assert_received :prepared_instructions

      store = Durable.store(c.h)

      assert {:ok, %{status: :claimed, effects: [], record: record}} =
               Continuation.get(store, id, diagnostics: true)

      wait_until(record["execution"]["lease_until"])

      assert {:ok,
              %{
                status: :recovery_required,
                error: "rate_limited (infinity), host recovery required",
                diagnostic: %{type: "rate_limited", wait_ms: :infinity},
                retry_at: nil
              }} =
               Durable.status(c.h, id)

      assert :ok = perform(c, id)
      assert {:ok, %{record: ^record}} = Continuation.get(store, id, diagnostics: true)
      refute_received :model_effect
      refute_received :prepared_instructions

      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :limiter], nil))

      assert {:ok, %{status: :ready}} =
               Continuation.recover(store, id,
                 record_id: record["record_id"],
                 revision: record["revision"],
                 operation_id: "recover-dynamic-instructions",
                 actor: :host,
                 authorize: fn :host, :recover, _ -> {:ok, "operator"} end
               )

      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert :ok = perform(c, id)
      assert {:ok, %Job{status: :succeeded, error: nil}} = Durable.status(c.h, id)
      assert_received :prepared_instructions
      assert_received :model_effect
      refute_received :model_effect
    end

    test "a shared quota refusal after confirmed effects does not release the claim", c do
      shared_quota(c, rpm: 1)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")
      assert :ok = perform(c, id)
      assert_received :effect

      assert {:ok, %{status: :claimed, effects: effects}} =
               Continuation.get(Durable.store(c.h), id)

      assert Enum.sort(Enum.map(effects, &{&1.kind, &1.state})) == [
               {:model, :confirmed},
               {:tool, :confirmed}
             ]

      assert :ok = perform(c, id)
      refute_received :effect
    end

    test "waiting expires while the receipt or C7 table remains locked", c do
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "input")

      for table <- ["exagent_jobs", "exagent_snapshots"] do
        # The lock stays held until the waiter returns. A query ignoring its
        # budget cannot produce a confirmed answer while it is held.
        assert {:ok, :released} =
                 TestRepo.transact(fn ->
                   TestRepo.query!("LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE")
                   waiter = Task.async(fn -> Durable.wait(c.h, id, 40) end)
                   assert Task.await(waiter, 2_000) == {:error, :timeout}
                   {:ok, :released}
                 end)
      end

      assert {:ok, %{status: :queued}} = Durable.status(c.h, id)
    end

    test "concurrent starts, restart, terminal ACK replay and Server notice", c do
      id = Durable.new_id()

      replies =
        1..8
        |> Task.async_stream(fn _ -> Durable.start(c.h, id, @ref, "private") end)
        |> Enum.to_list()

      assert Enum.all?(replies, &(&1 == {:ok, {:ok, id}}))
      assert {:error, :conflict} = Durable.start(c.h, id, @ref, "changed")

      assert {:error, :conflict} =
               Durable.start(c.h, id, @ref, "private", active_time_limit_ms: 100)

      assert {:ok, %{status: :queued}} = Durable.status(c.h, id)

      assert [[%{"namespace" => _, "job_id" => ^id} = args]] =
               TestRepo.query!(
                 "SELECT args FROM exagent_oban_test.oban_jobs WHERE args->>'namespace'=$1",
                 [c.ns]
               ).rows

      assert map_size(args) == 2

      stop_supervised!(@oban)
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "private")
      unavailable = Durable.new_id()
      assert {:error, :unavailable} = Durable.start(c.h, unavailable, @ref, "new")
      assert {:error, :not_found} = Durable.status(c.h, unavailable)
      start_supervised!({Oban, c.oban_opts}, id: @oban)
      waiter = Task.async(fn -> Durable.wait(c.h, id, 10_000) end)
      assert %{success: 1} = drain()

      assert {:ok, %Job{id: ^id, backend: :durable, status: :succeeded, result: "done"}} =
               Task.await(waiter)

      assert_receive :effect
      assert_receive :notified
      assert_receive :resolved
      assert {:ok, %{notification: "admitted"}} = Durable.status(c.h, id)

      assert_receive {:notice,
                      [
                        %ExAgent.Message.Part.JobNotice{
                          job_id: ^id,
                          status: :succeeded,
                          tool_name: "extract"
                        }
                      ]}

      server = Agent.get(__MODULE__.Host, &get_in(&1, [c.ns, :server]))
      assert {:ok, notice_key} = Durable.notification_key(c.h, id)
      assert {:ok, %{request_id: ^id}} = Server.receipt(server, notice_key)
      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      refute_received :resolved
      refute_received :effect
      refute_received :notified
      [status, wait] = Durable.tools(c.h, max_wait_seconds: 1)
      assert status.name == "job_status" and wait.name == "wait_job"

      args = %{"job_id" => id}

      result = %{
        "job_id" => id,
        "name" => "extract",
        "status" => "succeeded",
        "result" => "done",
        "usage_status" => "unknown",
        "cost_status" => "unknown",
        "cost_cents" => nil
      }

      assert {:ok, %Job{usage: usage}} = Durable.status(c.h, id)

      durable_result =
        Map.merge(result, %{"notification" => "admitted", "usage" => Usage.to_map(usage)})

      assert status.call.(args) == durable_result
      assert wait.call.(Map.put(args, "seconds", 1)) == durable_result

      volatile = start_supervised!(Jobs)
      assert {:ok, _} = Jobs.start(volatile, "extract", fn -> "done" end, id: id)
      [volatile_status, volatile_wait, _] = Jobs.tools(volatile)
      assert volatile_wait.call.(Map.put(args, "seconds", 1)) == result
      assert volatile_status.call.(args) == result

      other = Durable.new(Worker, "another-tenant", oban: @oban)
      assert {:error, :not_found} = Durable.status(other, id)
      [other_status, other_wait] = Durable.tools(other)
      [empty_status, empty_wait, _] = Jobs.tools(start_supervised!(Jobs, id: :empty))

      assert %{"job_id" => ^id, "status" => "unknown", "code" => "not_found"} =
               missing =
               other_status.call.(args)

      assert other_wait.call.(Map.put(args, "seconds", 1)) == missing
      assert empty_status.call.(args) == missing
      assert empty_wait.call.(Map.put(args, "seconds", 1)) == missing
    end

    test "an unconfirmed external effect requires C7 reconciliation and never reruns", c do
      mode(c, :unknown)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "pay")
      assert %{success: 1} = drain()
      assert_receive :effect
      assert {:ok, %{status: :recovery_required}} = Durable.wait(c.h, id, 500)
      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      refute_received :effect
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id)
      effect = Enum.find(run.effects, &(&1.tool_name == "count"))

      assert {:ok, %{status: :ready}} =
               Continuation.reconcile(
                 store,
                 id,
                 effect.effect_id,
                 %{"status" => "succeeded", "data" => "verified externally"},
                 record_id: run.record_id,
                 revision: run.revision,
                 operation_id: "resolve",
                 actor: :operator,
                 authorize: fn :operator, :reconcile, _ -> {:ok, "reviewer"} end
               )

      assert {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      assert {:ok, %{result: "done", status: :succeeded}} = Durable.status(c.h, id)
      refute_received :effect
    end

    test "worker death inside an admitted tool leaves its C7 intent for recovery", c do
      mode(c, :hold)
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "interrupt", lease_ms: 1_500)
      job = %Oban.Job{conf: Oban.config(@oban), args: %{"namespace" => c.ns, "job_id" => id}}
      {pid, monitor} = spawn_monitor(fn -> Worker.perform(job) end)
      assert_receive :effect, 2_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id, diagnostics: true)
      assert run.status == :executing

      Process.sleep(
        max(0, run.record["execution"]["lease_until"] - System.system_time(:millisecond) + 1)
      )

      assert :ok = Worker.perform(job)
      assert {:ok, %{status: :recovery_required}} = Durable.status(c.h, id)

      assert {:ok, %{status: :uncertain}} =
               Continuation.recover(store, id,
                 record_id: run.record_id,
                 revision: run.revision,
                 operation_id: "worker-died",
                 actor: :host,
                 authorize: fn :host, :recover, _ -> {:ok, "operator"} end
               )

      assert :ok = Worker.perform(job)
      refute_received :effect
    end

    test "a live delivery renews while its model holds the job and the next wake never duplicates it",
         c do
      mode(c, :hold_model)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "work", lease_ms: 1_200)
      delivery = Task.async(fn -> perform(c, id) end)
      assert_receive :model_effect, 5_000

      store = Durable.store(c.h)
      {:ok, first} = Continuation.get(store, id, diagnostics: true)
      until_ms = first.record["execution"]["lease_until"]
      Process.sleep(max(0, until_ms - System.system_time(:millisecond) + 30))

      assert {:ok, %{status: :running}} = Durable.status(c.h, id)
      assert {:snooze, 5} = perform(c, id)
      refute_received :model_effect

      send(delivery.pid, :release_model)
      assert :ok = Task.await(delivery, 5_000)
      assert {:ok, %{status: :succeeded}} = Durable.status(c.h, id)
      refute_received :model_effect
    end

    test "worker loss during the model request preserves one intent and spends its active reservation",
         c do
      mode(c, :hold_model)
      id = Durable.new_id()

      {:ok, ^id} =
        Durable.start(c.h, id, @ref, "work", lease_ms: 700, active_time_limit_ms: 20_000)

      {pid, monitor} = spawn_monitor(fn -> perform(c, id) end)
      assert_receive :model_effect, 2_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id, diagnostics: true)

      Process.sleep(
        max(0, run.record["execution"]["lease_until"] - System.system_time(:millisecond) + 5)
      )

      assert :ok = perform(c, id)

      assert {:ok,
              %{status: :recovery_required, diagnostic: %{type: "continuation_lease_expired"}}} =
               Durable.status(c.h, id)

      assert {:ok, %{status: :uncertain}} =
               Continuation.recover(store, id,
                 record_id: run.record_id,
                 revision: run.revision,
                 operation_id: "model-worker-loss",
                 actor: :host,
                 authorize: fn _, _, _ -> {:ok, "operator"} end
               )

      assert :ok = perform(c, id)
      assert {:ok, %{status: :recovery_required}} = Durable.status(c.h, id)
      {:ok, state} = Continuation.get(store, id, diagnostics: true)
      assert [%{kind: :model}] = state.effects

      assert %{"limit_ms" => 20_000, "remaining_ms" => 0, "reserved_ms" => nil} =
               get_in(state.record, ~w(execution progress active_budget))

      refute_received :model_effect
    end

    test "a retry rejected by the model codec leaves a lost job request reconcilable", c do
      mode(c, :hold_model)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "work", lease_ms: 900)
      {pid, monitor} = spawn_monitor(fn -> perform(c, id) end)
      assert_receive :model_effect, 2_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

      store = Durable.store(c.h)

      assert {:ok, %{status: :executing, lease_until: horizon} = run} =
               Continuation.get(store, id)

      Process.sleep(max(0, horizon - System.system_time(:millisecond) + 5))
      auth = [actor: :host, authorize: fn :host, _, _ -> {:ok, "operator"} end]

      assert {:ok, %{status: :uncertain}} =
               Continuation.recover(
                 store,
                 id,
                 auth ++
                   [record_id: run.record_id, revision: run.revision, operation_id: "recover"]
               )

      assert {:ok, %{retryable_effects: [binding]} = original} = Continuation.get(store, id)
      assert {:ok, agent, leaf, _} = Worker.resolve(c.ns, @ref)
      bad_leaf = put_in(leaf.model_codec.load, fn _, _ -> {:error, :broken_codec} end)

      assert {:error, :model_state_not_restorable} =
               Continuation.retry_effect(
                 store,
                 id,
                 binding,
                 auth ++
                   [
                     operation_id: "retry-model",
                     idempotency_key: "job-key",
                     accept_duplicate_risk: true,
                     agent: agent,
                     continuation: bad_leaf
                   ]
               )

      assert {:ok, ^original} = Continuation.get(store, id)
      assert :ok = perform(c, id)
      assert {:ok, %{status: :recovery_required}} = Durable.status(c.h, id)
      refute_received :model_effect

      response =
        Message.new_response([%Message.Part.Text{content: "original reply"}],
          finish_reason: :stop
        )

      assert {:ok, %{status: :ready}} =
               Continuation.reconcile_model(
                 store,
                 id,
                 binding.effect_id,
                 %{response: response, model_data: %{"index" => 1}},
                 auth ++
                   [
                     record_id: original.record_id,
                     revision: original.revision,
                     operation_id: "confirm-original",
                     agent: agent,
                     continuation: leaf
                   ]
               )

      assert :ok = perform(c, id)
      assert {:ok, %{status: :succeeded, result: "original reply"}} = Durable.status(c.h, id)
      refute_received :model_effect
    end

    test "an incomplete model terminal leaves a recoverable intent and no tool effects", c do
      mode(c, :incomplete_terminal)
      id = Durable.new_id()

      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "Run", lease_ms: 1_500)
      delivery = drain()
      assert delivery.success + delivery.snoozed == 1

      assert_received {:job_terminal,
                       %RunError{
                         reason: {:incomplete_response, :cancelled},
                         partial: %{status: :failed, pending_response: pending, usage: usage}
                       }}

      assert pending.finish_reason == :cancelled
      assert %Usage{input_tokens: 7, output_tokens: nil} = usage
      assert usage.accounting["availability"]["output"] == "unavailable"
      assert {:ok, %{status: :recovery_required, result: nil}} = Durable.wait(c.h, id, 3_000)

      assert {:ok, %{record: record, effects: [%{kind: :model, phase: :intent, state: :running}]}} =
               Continuation.get(Durable.store(c.h), id, diagnostics: true)

      assert {:ok, [%Message.Request{}]} =
               Message.from_json(record["snapshot"]["message_history"])

      refute_received :effect
    end

    test "an approved delivery resumes the same budget and effects", c do
      mode(c, :approve)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "review", active_time_limit_ms: 15_000)
      assert %{snoozed: 1} = drain()
      assert {:ok, %{status: :pending}} = Durable.status(c.h, id)
      refute_received :effect
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id, diagnostics: true)
      assert %{"limit_ms" => 15_000} = get_in(run.record, ~w(execution progress active_budget))
      {:ok, [item]} = Continuation.pending(store, id)

      assert {:ok, _} =
               Continuation.decide(store, item, :approve,
                 actor: :operator,
                 authorize: fn :operator, :approve, _ -> {:ok, "reviewer"} end
               )

      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      assert {:ok, %{status: :succeeded, result: "done"}} = Durable.status(c.h, id)
      assert_receive :effect
      refute_received :effect
    end

    test "a spent request budget holds the same run without dispatching another model", c do
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "budget", request_limit: 1)
      drain()
      assert_receive :effect
      {:ok, %{effects: effects}} = Continuation.get(Durable.store(c.h), id)
      assert Enum.count(effects, &(&1.kind == :model)) == 1
      assert {:ok, %{status: status}} = Durable.status(c.h, id)
      assert status in [:blocked, :running, :recovery_required]
      {:ok, ^id} = Durable.wake(c.h, id)
      drain()
      refute_received :effect
      {:ok, %{effects: ^effects}} = Continuation.get(Durable.store(c.h), id)
    end

    test "standalone tool uses durable validation, returns its outcome and only dispatches once",
         c do
      mode(c, :tool)
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "{}")
      assert %{success: 1} = drain()
      assert {:ok, %{status: :succeeded, result: text}} = Durable.status(c.h, id)
      assert Jason.decode!(text) == %{"status" => "succeeded", "content" => "confirmed"}

      snippet =
        DocumentationSnippet.block(
          "docs/guides/recipes/continuation-jobs.md",
          "## Durable background agents and tools with Oban",
          2
        )

      assert {{:ok, %{output: "Tool result: confirmed"}}, _} =
               DocumentationSnippet.eval(snippet, jobs: c.h, id: id)

      assert_received :effect
      {:ok, ^id} = Durable.wake(c.h, id)
      drain()
      refute_received :effect
      invalid = Durable.new_id()
      {:ok, ^invalid} = Durable.start(c.h, invalid, @ref, "[1, 2]")
      drain()
      assert {:ok, %{status: :failed, result: rejected}} = Durable.status(c.h, invalid)
      assert Jason.decode!(rejected)["status"] == "invalid_arguments"
      refute_received :effect
    end

    test "standalone tool schema rejection is a confirmed terminal job result", c do
      mode(c, :schema_tool)
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "{}")
      assert %{success: 1} = drain()
      assert {:ok, %{status: :failed, result: text}} = Durable.status(c.h, id)
      assert %{"status" => "tool_error", "content" => notice} = Jason.decode!(text)
      assert notice =~ "did not match its schema"
      refute text =~ "private durable value"
      assert_received :effect

      assert {:ok, %{effects: effects}} = Continuation.get(Durable.store(c.h), id)

      assert [%{state: :confirmed, status: :tool_error, phase: :final}] =
               Enum.filter(effects, &(&1.kind == :tool))

      {:ok, ^id} = Durable.wake(c.h, id)
      drain()
      refute_received :effect
    end

    test "lost initial checkpoint and lost Server ACK remain fenced", c do
      # The first model dump runs after reserving delivery and before the
      # first C7 checkpoint. Interrupt the actual worker at that boundary.
      mode(c, :crash_initial_dump)
      id = Durable.new_id()
      opts = [lease_ms: 1_500]
      {:ok, ^id} = Durable.start(c.h, id, @ref, "start", opts)
      {pid, monitor} = spawn_monitor(fn -> perform(c, id) end)
      assert_receive {:initial_dump, ^pid}, 3_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2_000
      assert_received :resolved
      assert {:ok, %{phase: "started", starting_until: until_ms}} = Storage.read(c.h, id)
      assert {:error, :not_found} = Continuation.get(Durable.store(c.h), id)
      assert {:ok, %{status: :starting}} = Durable.status(c.h, id)
      assert {:error, :conflict} = Durable.retire_start(c.h, id)
      assert {:snooze, 5} = perform(c, id)
      wait_until(until_ms)
      mode(c, :ok)
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "start", opts)
      assert {:error, :conflict} = Durable.start(c.h, id, @ref, "other", opts)

      assert %{success: 1} = drain()
      assert {:ok, %{status: :recovery_required}} = Durable.status(c.h, id)
      assert {:error, :not_found} = Continuation.get(Durable.store(c.h), id)
      refute_received :resolved
      refute_received :effect
      assert :ok = Durable.retire_start(c.h, id)
      owner = self()

      receiver =
        spawn(fn ->
          receive do
            {:"$gen_call", _, {:keyed, :send_message, notice, opts}} ->
              send(owner, {:notice_sent, notice, opts})
          end
        end)

      original =
        Agent.get_and_update(
          __MODULE__.Host,
          &get_and_update_in(&1, [c.ns, :server], fn previous -> {previous, receiver} end)
        )

      {:ok, ^id} = Durable.wake(c.h, id)
      drain()

      assert_receive {:notice_sent,
                      %ExAgent.Message.Part.JobNotice{job_id: ^id, status: :cancelled}, opts}

      assert opts[:request_id] == id
      assert {:ok, opts[:idempotency_key]} == Durable.notification_key(c.h, id)

      assert {:ok, %{status: :cancelled, notification: "unconfirmed"}} =
               Durable.status(c.h, id)

      # A fresh, available target makes an accidental resend observable.
      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], original))
      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      assert :ok = Durable.reconcile_notice(c.h, id, :admitted)
      assert {:error, :conflict} = Durable.reconcile_notice(c.h, id, :abandon)
      refute_receive :notified, 50
      refute_received :effect
    end

    test "expired first delivery and pruning cannot revive an old ID", c do
      id = Durable.new_id(500)
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "late")
      Process.sleep(510)
      assert %{success: 1} = drain()
      refute_received :resolved
      assert {:ok, %{status: :expired}} = Durable.status(c.h, id)
      {:ok, ^id} = Durable.wake(c.h, id)
      assert {:ok, 1} = Durable.prune(c.h, id)
      assert %{cancelled: 1} = drain()
      assert {:error, :expired} = Durable.start(c.h, id, @ref, "late")
      assert {:error, :not_found} = Durable.status(c.h, id)
      refute_received :effect
    end

    test "maintenance folds only expired ordinary tombstones into a rollback-proof floor", c do
      now = System.system_time(:millisecond)
      expires = now - 10_000

      retired =
        for expiry <- [expires - 1, expires] do
          nonce = :crypto.strong_rand_bytes(Schema.ordinary_nonce_bytes())
          id = "job_" <> Base.url_encode64(<<expiry::64, nonce::binary>>, padding: false)

          TestRepo.query!(
            """
            INSERT INTO exagent_jobs (scope, id, token, spec, phase, expires_at)
            VALUES ($1, $2, '', ''::bytea, 'pruned', $3)
            """,
            [c.h.scope, id, expiry]
          )

          id
        end

      ordinary = Durable.new_id()
      legacy = Durable.stable_id(:crypto.strong_rand_bytes(16), expires)

      for {id, expiry} <- [{ordinary, now + 86_400_000}, {legacy, expires}] do
        TestRepo.query!(
          """
          INSERT INTO exagent_jobs (scope, id, token, spec, phase, expires_at)
          VALUES ($1, $2, '', ''::bytea, 'pruned', $3)
          """,
          [c.h.scope, id, expiry]
        )
      end

      live = Durable.new_id()
      assert {:ok, ^live} = Durable.start(c.h, live, @ref, "still queued")

      assert {:ok, 1} = Storage.purge_retired(TestRepo, 1)
      assert {:ok, 1} = Storage.purge_retired(TestRepo, 1)
      assert {:ok, 0} = Storage.purge_retired(TestRepo, 1)

      assert %{rows: remaining} =
               TestRepo.query!("SELECT id FROM exagent_jobs WHERE scope = $1", [c.h.scope])

      assert Enum.sort(remaining) == Enum.sort([[ordinary], [legacy], [live]])
      assert {:ok, %{status: :queued}} = Durable.status(c.h, live)

      # The actual admission predicate sees a clock before the embedded expiry.
      Process.put(ClockRepo, expires - 2)
      h = %{c.h | repo: ClockRepo}

      for id <- retired do
        assert {:error, :expired} = Durable.start(h, id, @ref, "late")
        assert {:cancel, :not_found} = perform(c, id)
      end

      refute_received :effect
    end

    test "inline delivery is rejected before admission; a rolled back transaction has no jobs",
         c do
      id = Durable.new_id()

      assert {:error, {:unsupported, :inline_delivery}} =
               Oban.Testing.with_testing_mode(:inline, fn ->
                 Durable.start(c.h, id, @ref, "rollback")
               end)

      assert {:error, :rollback} =
               TestRepo.transact(fn ->
                 assert {:ok, ^id} = Durable.start(c.h, id, @ref, "rollback")
                 {:error, :rollback}
               end)

      assert {:error, :not_found} = Durable.status(c.h, id)
      assert %{success: 0} = drain()
    end

    test "each distinct admission receives an executable first delivery", c do
      h = Durable.new(WorkerUniqueByModule, c.ns, oban: @oban)
      on_exit(fn -> clean_receipts(h) end)

      for _ <- 1..2 do
        id = Durable.new_id()
        assert {:ok, ^id} = Durable.start(h, id, @ref, "work")
      end

      assert %{success: 2} = drain()
      assert_received :effect
      assert_received :effect
    end

    test "a drain inside an outer transaction cannot run a tool or admit a Server notice", c do
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "work")
      server = Agent.get(__MODULE__.Host, &get_in(&1, [c.ns, :server]))
      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], __MODULE__.Absent))

      assert {:error, :rollback} =
               TestRepo.transact(fn ->
                 assert {:error, {:unsupported, :transactional_delivery}} = perform(c, id)
                 assert %{failure: 1} = drain()
                 {:error, :rollback}
               end)

      assert {:ok, %{status: :queued}} = Durable.status(c.h, id)
      refute_received :resolved
      assert {:error, :unavailable} = perform(c, id)
      assert_receive :effect
      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], server))

      assert {:error, :rollback} =
               TestRepo.transact(fn ->
                 assert %{failure: 1} = drain()
                 {:error, :rollback}
               end)

      refute_received :notified
      assert %{success: 1} = drain()
      assert_receive :notified
      assert :ok = perform(c, id)
      refute_received :effect
      refute_received :notified
    end

    test "a handle cannot enqueue through a replacement instance on another Repo", c do
      stop_supervised!(@oban)
      opts = Keyword.take(TestRepo.config(), [:hostname, :port, :database, :username, :password])
      start_supervised!({OtherRepo, opts})
      start_supervised!({Oban, Keyword.put(c.oban_opts, :repo, OtherRepo)}, id: @oban)
      id = Durable.new_id()

      assert {:error, :rollback} =
               TestRepo.transact(fn ->
                 assert {:error, :unavailable} = Durable.start(c.h, id, @ref, "work")
                 {:error, :rollback}
               end)

      assert {:error, :not_found} = Durable.status(c.h, id)
      assert %{success: 0, cancelled: 0} = drain()
    end

    test "a custom conversation table does not replace the durable Jobs C7 table", c do
      schema = "jobs_store_test_#{System.unique_integer([:positive])}"
      TestRepo.query!("CREATE SCHEMA #{schema}")
      on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

      stop_supervised!(@oban)
      opts = Keyword.take(TestRepo.config(), [:hostname, :port, :database, :username, :password])
      start_supervised!({OtherRepo, Keyword.put(opts, :parameters, search_path: schema)})
      oban_opts = Keyword.merge(c.oban_opts, repo: OtherRepo, notifier: Oban.Notifiers.Isolated)
      start_supervised!({Oban, oban_opts}, id: @oban)
      assert :ok = Store.Postgres.migrate(OtherRepo, "saas_snapshots")
      OtherRepo.query!(Durable.migration_sql())

      h = Durable.new(Worker, c.ns, oban: @oban)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(h, id, @ref, "work")
      assert {:error, :missing_exagent_snapshots_table} = Durable.status(h, id)
      assert {:error, :missing_exagent_snapshots_table} = perform(c, id)
      assert %{failure: 1} = drain()
      refute_received :resolved
      refute_received :effect

      assert :ok = Store.Postgres.migrate(OtherRepo)
      assert {:ok, %{status: :queued}} = Durable.status(h, id)
      assert {:ok, ^id} = Durable.wake(h, id)
      assert %{success: 1} = drain()
      assert {:ok, %{status: :succeeded, notification: "admitted"}} = Durable.status(h, id)
      assert_received :effect
      refute_received :effect

      stop_supervised!(@oban)
      stop_supervised!(OtherRepo)

      assert {:error, :unavailable} = Durable.status(h, id)
      assert {:error, :unavailable} = Durable.wait(h, id, 1_000)

      [status, wait] = Durable.tools(h)
      args = %{"job_id" => id}

      assert %{"job_id" => ^id, "status" => "unknown", "code" => "unavailable"} =
               unavailable =
               status.call.(args)

      assert wait.call.(Map.put(args, "seconds", 1)) == unavailable
    end

    test "admissions and C7 reads and writes keep payloads out of Ecto query events", c do
      marker = "synthetic-private-job-prompt"
      tag = make_ref()
      event = TestRepo.config()[:telemetry_prefix] ++ [:query]
      :ok = :telemetry.attach(tag, event, &__MODULE__.observe_query/4, {self(), marker})
      on_exit(fn -> :telemetry.detach(tag) end)
      TestRepo.query!("SELECT $1::text", [marker], log: false)
      assert_received :observed_payload
      id = Durable.new_id()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, ^id} = Durable.start(c.h, id, @ref, marker)
          assert %{success: 1} = drain()
          assert {:ok, %{status: :succeeded}} = Durable.status(c.h, id)
        end)

      refute log =~ marker
      refute_received :observed_payload
    end

    test "pending delivery observes the earlier C7 deadline for both status and wake-up", c do
      mode(c, :deadline)
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "review")
      assert {:snooze, seconds} = perform(c, id)
      assert seconds in 1..2
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id, diagnostics: true)
      {:ok, [item]} = Continuation.pending(store, id)

      Process.sleep(
        max(0, run.record["execution"]["deadline_at"] - System.system_time(:millisecond) + 5)
      )

      assert {:error, :expired} =
               Continuation.decide(store, item, :approve,
                 actor: :host,
                 authorize: fn _, _, _ -> {:ok, "host"} end
               )

      assert {:ok, %{status: :expiry_due}} = Durable.status(c.h, id)
      assert {:snooze, 1} = perform(c, id)
      assert {:ok, %{status: :expired}} = Durable.status(c.h, id)
      refute_received :effect
    end

    test "a durable job snoozes until its timer and resumes on redelivery", c do
      for sql <- Store.Postgres.migration_sql(:up, version: 7), do: TestRepo.query!(sql)
      store = Durable.store(c.h)
      assert {:ok, now} = Store.recovery_clock(store)
      at = now + 2_000

      Agent.update(
        __MODULE__.Host,
        &update_in(&1[c.ns], fn host ->
          Map.merge(host, %{mode: :timer, wake_at: at})
        end)
      )

      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "wait")
      assert {:snooze, seconds} = perform(c, id)
      assert seconds in 1..2
      assert_received :effect
      expected = DateTime.from_unix!(at, :millisecond)
      assert {:ok, %Job{status: :pending, retry_at: ^expected}} = Durable.status(c.h, id)

      wait_until(at)
      assert {:snooze, 1} = perform(c, id)
      assert {:ok, %Job{status: :ready, retry_at: nil}} = Durable.status(c.h, id)
      assert :ok = perform(c, id)

      assert {:ok, %Job{status: :succeeded, result: "done", retry_at: nil}} =
               Durable.status(c.h, id)

      refute_received :effect
    end

    test "a Server admission refusal leaves the notice available after correcting the limit", c do
      server = Agent.get(__MODULE__.Host, &get_in(&1, [c.ns, :server]))

      small =
        start_supervised!(
          {Server, agent: ExAgent.new(model: %ExAgent.Models.Test{}), max_input_bytes: 128},
          id: :small
        )

      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], small))
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "work")
      assert {:error, _} = perform(c, id)

      assert {:ok,
              %Job{
                id: ^id,
                name: "extract",
                backend: :durable,
                status: :succeeded,
                result: "done",
                error: nil,
                started_at: nil,
                finished_at: nil,
                notification: "pending"
              } = pending} = Durable.status(c.h, id)

      assert_received :effect
      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], server))
      assert {:ok, ^pending} = Durable.wait(c.h, id, 1_000)
      assert {:error, {:unsupported, :durable_notification}} = Jobs.notify_server(server, pending)
      assert :ok = perform(c, id)
      assert_receive :notified
      assert {:ok, %{notification: "admitted"}} = Durable.status(c.h, id)
      refute_received :effect
    end

    test "a nil notice destination selects query-only delivery", c do
      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], nil))
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "work")
      assert %{success: 1} = drain()

      assert {:ok, %Job{id: ^id, status: :succeeded, result: "done", notification: "disabled"}} =
               Durable.wait(c.h, id, 1_000)

      refute_received :notified
    end

    test "an incompatible approval callback holds the admission until its resolver is repaired",
         c do
      mode(c, :callback)
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "{}")
      assert %{success: 1} = drain()

      assert {:ok,
              %{
                status: :blocked,
                diagnostic: %{type: "invalid_continuation_configuration"},
                error: "invalid_continuation_configuration"
              }} = Durable.status(c.h, id)

      assert {:error, :not_found} = Continuation.get(Durable.store(c.h), id)
      mode(c, :tool)
      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      assert_received :effect
      refute_received :effect
    end

    test "pruning erases content and excludes the ID even while its embedded expiry is in the future",
         c do
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "private")
      # Expire the receipt in isolation to simulate a pruning clock ahead of the current clock.
      TestRepo.query!("UPDATE exagent_jobs SET expires_at = 0 WHERE scope=$1 AND id=$2", [
        c.h.scope,
        id
      ])

      assert %{success: 1} = drain()
      assert {:ok, 1} = Durable.prune(c.h, id)
      assert {:error, :not_found} = Durable.status(c.h, id)
      assert {:error, :expired} = Durable.start(c.h, id, @ref, "private")

      assert [[0]] =
               TestRepo.query!(
                 "SELECT octet_length(spec) FROM exagent_jobs WHERE scope=$1 AND id=$2",
                 [c.h.scope, id]
               ).rows

      assert %{success: 0} = drain()
      refute_received :effect
    end

    test "subject erasure redacts the admission and fences a queued Oban delivery", c do
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "private input")
      s = Store.scoped(:ets, c.ns)

      assert {:ok, receipt} = ExAgent.Retention.erase(s, "chat", jobs: [{{Durable, c.h}, id}])
      assert %{jobs: [:deleted], tombstone: :sealed} = Map.new(receipt)

      assert {:cancel, :subject_erased} = perform(c, id)
      assert %{cancelled: 1, success: 0} = drain()
      assert {:error, :subject_erased} = Durable.wake(c.h, id)
      assert {:error, :subject_erased} = Durable.start(c.h, id, @ref, "late input")
      assert {:error, :not_found} = Continuation.get(Durable.store(c.h), id)

      assert [["pruned", 0, ""]] =
               TestRepo.query!(
                 "SELECT phase, octet_length(spec), token FROM exagent_jobs WHERE scope=$1 AND id=$2",
                 [c.h.scope, id]
               ).rows

      refute_received :resolved
      refute_received :effect
      refute_received :notified
    end

    test "a deferred durable Job keeps its remote task and fences Oban delivery", c do
      mode(c, :defer)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "private input")
      assert %{snoozed: 1} = drain()
      assert_received :effect

      job_store = Durable.store(c.h)

      assert {:ok, [%{kind: :external, meta: %{"task_id" => "external-job"}} = call]} =
               Continuation.pending(job_store, id)

      subject = Store.scoped(:ets, c.ns)
      options = [jobs: [{{Durable, c.h}, id}]]

      assert {:ok, receipt} = Retention.erase(subject, "chat", options)
      assert %{jobs: [{:retained, :open_external_deferral}]} = Map.new(receipt)

      assert {:cancel, :subject_erased} = perform(c, id)
      assert {:ok, %{status: :pending}} = Durable.status(c.h, id)

      assert {:ok, %{tools: [tool]}, _, _} = Worker.resolve(c.ns, @ref)

      assert {:ok, %{status: :approved}} =
               Continuation.supply_result(job_store, call, {:succeeded, "external receipt"},
                 actor: :host,
                 authorize: fn :host, :supply_result, _ -> {:ok, "host"} end,
                 tool: tool
               )

      assert {:ok, receipt} = Retention.erase(subject, "chat", options)
      assert %{jobs: [:deleted]} = Map.new(receipt)
      assert {:error, :not_found} = Durable.status(c.h, id)
      refute_received :effect
    end

    test "a job notice with an unconfirmed send retains its receipt for manual resolution", c do
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "private input")

      TestRepo.query!("UPDATE exagent_jobs SET notice='unconfirmed' WHERE scope=$1 AND id=$2", [
        c.h.scope,
        id
      ])

      s = Store.scoped(:ets, c.ns)
      results = start_supervised!(ExAgent.Tool.ResultStore.ETS)
      result_scope = "associated-job-run"
      assert :ok = ExAgent.Tool.ResultStore.ETS.put(results, result_scope, "ref", "private")

      options = [
        jobs: [{{Durable, c.h}, id}],
        result_store: [{{ExAgent.Tool.ResultStore.ETS, results}, result_scope}]
      ]

      assert {:ok, receipt} = ExAgent.Retention.erase(s, "chat", options)

      assert %{
               jobs: [{:retained, :job_delivery_unconfirmed}],
               result_store: [{:retained, :job_delivery_unconfirmed}]
             } = Map.new(receipt)

      assert {:cancel, :subject_erased} = perform(c, id)
      assert {:ok, %{notification: "unconfirmed"}} = Durable.status(c.h, id)
      assert {:ok, "private"} = ExAgent.Tool.ResultStore.ETS.fetch(results, result_scope, "ref")
      assert :ok = Durable.reconcile_notice(c.h, id, :abandon)

      assert {:ok, receipt} = ExAgent.Retention.erase(s, "chat", options)
      assert %{jobs: [:deleted], result_store: [:deleted]} = Map.new(receipt)

      assert {:error, :not_found} = Durable.status(c.h, id)
    end
  end

  def observe_query(_, _, meta, {owner, marker}) do
    if :binary.match(:erlang.term_to_binary({meta.params, meta.result}), marker) != :nomatch,
      do: send(owner, :observed_payload)
  end

  defp perform(c, id),
    do:
      Worker.perform(%Oban.Job{
        conf: Oban.config(@oban),
        args: %{"namespace" => c.ns, "job_id" => id}
      })

  defp mode(c, value), do: Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :mode], value))

  defp start_quota(c, opts) do
    limiter = start_supervised!({RateLimiter, [name: @limiter] ++ opts})
    Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :limiter], limiter))
    limiter
  end

  defp shared_quota(c, limits) do
    for sql <- QuotaPostgres.migration_sql(:up, version: 1), do: TestRepo.query!(sql)
    quota = QuotaPostgres.new(TestRepo, scope: c.ns)
    limits = if is_list(limits), do: %{"test" => limits}, else: limits
    start_quota(c, limits: limits, shared: [adapter: {QuotaPostgres, quota}])
    quota
  end

  defp occupy(quota, ttl, key \\ "test") do
    request = %{
      id: "occupy",
      key: key,
      limits: %{concurrency: 1},
      estimated_tokens: 0,
      ttl_ms: ttl
    }

    assert :ok = QuotaPostgres.acquire(quota, request, 1_000)
    request
  end

  defp wait_until(at), do: Process.sleep(max(0, at - System.system_time(:millisecond) + 5))

  defp clean_receipts(h) do
    rows =
      TestRepo.query!("DELETE FROM exagent_jobs WHERE scope = $1 RETURNING id", [h.scope]).rows

    for [id] <- rows do
      {:ok, key} = ExAgent.RuntimeIdentity.key(h.scope, :agent, id)
      TestRepo.query!("DELETE FROM exagent_snapshots WHERE key = $1", ["agent:" <> key])
    end
  end

  defp drain(opts \\ []), do: Oban.drain_queue(@oban, [queue: :exagent_durable_test] ++ opts)
end
