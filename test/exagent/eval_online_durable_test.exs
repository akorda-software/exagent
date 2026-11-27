defmodule ExAgent.EvalOnlineDurableTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Eval, Retention, Store, TestRepo, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Eval.Online
  alias ExAgent.Jobs.Durable
  alias ExAgent.Models.Test

  @moduletag :postgres
  @oban __MODULE__.Oban
  @prefix "exagent_eval_oban"
  @result [:exagent, :eval, :online, :result]
  @discard [:exagent, :eval, :online, :discard]
  @delivery [:exagent, :eval, :online, :delivery]

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: "exagent_eval_oban")
  end

  defmodule Worker do
    use ExAgent.Jobs.Durable, queue: :exagent_eval_test, max_attempts: 4

    @impl ExAgent.Jobs.Durable
    def resolve(namespace, %{"id" => "judge", "version" => "v1"} = ref) do
      evaluator = Agent.get(ExAgent.EvalOnlineDurableTest.Host, &Map.fetch!(&1, namespace))
      policy = %{"id" => "online-eval", "version" => "1"}
      Online.Durable.resolve(namespace, ref, evaluator, policy, version: "v1", content: true)
    end
  end

  defmodule SourceA do
    use ExAgent.Jobs.Durable, queue: :exagent_eval_source

    @impl ExAgent.Jobs.Durable
    def resolve(_namespace, ref) do
      tool = Tool.new(name: "source", takes_ctx: false, call: fn _ -> "confirmed" end)
      Durable.tool(ref, tool, ref)
    end
  end

  defmodule SourceB do
    use ExAgent.Jobs.Durable, queue: :exagent_eval_source

    @impl ExAgent.Jobs.Durable
    defdelegate resolve(namespace, ref), to: SourceA
  end

  setup do
    TestRepo.query!("CREATE SCHEMA IF NOT EXISTS exagent_eval_oban")
    Ecto.Migrator.up(TestRepo, 1, Migration, prefix: @prefix, log: false)
    TestRepo.query!(Durable.migration_sql())
    namespace = "eval-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    owner = self()

    evaluator =
      Eval.judge(
        model: %Test{
          script: [
            fn messages, _ ->
              send(owner, {:reviewed, List.last(messages).parts})
              "VERDICT: PASS"
            end
          ]
        },
        criteria: "Compare the answer to the task."
      )

    start_supervised!(%{
      id: :resolver,
      start: {Agent, :start_link, [fn -> %{namespace => evaluator} end, [name: __MODULE__.Host]]}
    })

    start_oban()
    jobs = Durable.new(Worker, namespace, oban: @oban)

    handler = {__MODULE__, namespace}

    :ok =
      :telemetry.attach_many(
        handler,
        [@result, @discard, @delivery],
        &__MODULE__.deliver/4,
        {namespace, self()}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    on_exit(fn ->
      TestRepo.query!("DELETE FROM exagent_eval_oban.oban_jobs WHERE args->>'namespace'=$1", [
        namespace
      ])
    end)

    %{namespace: namespace, evaluator: evaluator, jobs: jobs}
  end

  def deliver(event, _, %{scope: scope} = result, {scope, owner}),
    do: send(owner, {List.last(event), result})

  def deliver(_, _, _, _), do: :ok

  test "subject erasure uses the evaluation identity and retains an unconfirmed export", ctx do
    store = Store.scoped({Store.Postgres, TestRepo}, ctx.namespace)
    config = source_config(store)
    agent = ExAgent.new(model: %Test{label: "evaluated"})

    assert {:ok, %{run_id: run_id, continuation: reference}} =
             ExAgent.run(agent, "private", continuation: config)

    collector = start_supervised!({Online, Keyword.put(options(ctx), :store, store)})
    assert {:ok, :enqueued} = Online.offer(Online.handle(collector), {:continuation, reference})
    assert [[%{"job_id" => id}]] = admitted(ctx.namespace)
    stop_supervised!(Online)

    assert {:ok, :claimed} = Durable.claim_result_export(ctx.jobs, id)
    descriptor = {Online.Durable, {ctx.jobs, "judge", "v1"}}
    opts = [eval: [{descriptor, run_id}]]
    assert {:ok, retained} = Retention.erase(store, config.id, opts)
    assert retained[:eval] == [{:retained, :job_delivery_unconfirmed}]

    assert [["sending", bytes]] =
             TestRepo.query!(
               "SELECT result_export, octet_length(spec) FROM exagent_jobs WHERE scope = $1 AND id = $2",
               [ctx.jobs.scope, id]
             ).rows

    assert bytes > 0

    assert :ok = Durable.confirm_result_export(ctx.jobs, id)
    assert {:ok, deleted} = Retention.erase(store, config.id, opts)
    assert deleted[:eval] == [:deleted]
    assert {:error, :not_found} = Durable.status(ctx.jobs, id)
    assert %{cancelled: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    refute_received {:reviewed, _}
  end

  test "restarts with an admitted job and exports the confirmed grade once across restarts",
       ctx do
    store = Store.scoped({Store.Postgres, TestRepo}, ctx.namespace)
    owner = self()

    opts =
      Keyword.merge(options(ctx),
        store: store,
        otel: fn body ->
          send(owner, {:otlp, log_id(body)})
          :ok
        end
      )

    agent = ExAgent.new(model: %Test{label: "private-target-output"})

    assert {:ok, %{run_id: run_id, continuation: reference}} =
             ExAgent.run(agent, "private-target-input", continuation: source_config(store))

    terminal = {:continuation, reference}
    approved = %{output: "approved-review-output"}
    queue = start_supervised!({Online, opts}, id: :first) |> Online.handle()
    assert {:ok, :enqueued} = Online.offer(queue, terminal, content: approved)
    assert [[%{"job_id" => job, "namespace" => ns} = args]] = admitted(ctx.namespace)
    assert ns == ctx.namespace
    assert map_size(args) == 2

    assert [[spec]] =
             TestRepo.query!("SELECT spec FROM exagent_jobs WHERE scope=$1 AND id=$2", [
               ctx.jobs.scope,
               job
             ]).rows

    assert spec =~ "approved-review-output"
    refute spec =~ "private-target"
    assert {:ok, %{status: :queued}} = Durable.status(ctx.jobs, job)
    assert {:error, :full} = Online.offer(queue, {:run, ExAgent.run(agent, "more")})
    refute_receive {:result, _}, 20

    stop_supervised!(:first)
    stop_supervised!(:oban)
    start_oban()
    queue = start_supervised!({Online, opts}, id: :second) |> Online.handle()
    assert {:ok, :enqueued} = Online.offer(queue, {:run, ExAgent.run(agent, "other-run")})
    assert_receive {:discard, %{reason: :full}}, 1_000
    assert [[^args]] = admitted(ctx.namespace)

    stop_supervised!(:second)
    recovered = start_supervised!({Online, opts}, id: :recovered)
    queue = Online.handle(recovered)

    assert {:ok, :enqueued} =
             Online.offer(queue, terminal, content: %{output: "later-offer-must-not-replace"})

    assert {:ok, :duplicate} = Online.offer(queue, terminal, content: approved)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)

    assert_receive {:reviewed, parts}
    assert %ExAgent.Message.Part.User{content: prompt} = List.last(parts)
    assert prompt =~ "approved-review-output"
    refute prompt =~ "private-target"
    refute prompt =~ "later-offer"

    assert_receive {:result,
                    %{
                      id: evaluation_id,
                      source: "continuation",
                      run_id: ^run_id,
                      score: 1.0,
                      label: "pass",
                      grading: %{"requests" => 1}
                    }},
                   3_000

    assert_receive {:otlp, ^evaluation_id}
    assert_receive {:delivery, %{id: ^evaluation_id, status: :dispatched}}
    assert {:ok, %{status: :succeeded}} = Durable.status(ctx.jobs, job)
    assert [[^args]] = admitted(ctx.namespace)

    await_seen(recovered)
    stop_supervised!(:recovered)
    stop_supervised!(:oban)
    start_oban()

    rotated_opts =
      Keyword.put(opts, :grading_backend, {:durable, ctx.jobs, future_expiry() + 5_000})

    restarted = start_supervised!({Online, rotated_opts}, id: :restarted)
    assert {:ok, :enqueued} = Online.offer(Online.handle(restarted), terminal, content: approved)
    await_seen(restarted)

    refute_received {:result, _}
    refute_received {:otlp, _}
    refute_received {:delivery, _}
    assert [[^args]] = admitted(ctx.namespace)
    assert export_state(ctx.jobs, job) == "dispatched"

    assert {:ok, ^job} = Durable.wake(ctx.jobs, job)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    refute_receive {:reviewed, _}
    refute_receive {:result, _}
  end

  test "another collector cannot replay an export in progress or after its callback dies", ctx do
    owner = self()

    opts =
      Keyword.put(options(ctx), :otel, fn body ->
        send(owner, {:exporting, self(), log_id(body)})
        receive do: (:finish -> :ok)
      end)

    agent = ExAgent.new(model: %Test{label: "confirmed"})
    terminal = {:run, ExAgent.run(agent, "task")}
    first = start_supervised!({Online, opts}, id: :first)

    assert {:ok, :enqueued} =
             Online.offer(Online.handle(first), terminal, content: %{output: "ok"})

    assert [[%{"job_id" => job} = args]] = admitted(ctx.namespace)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    assert_receive {:reviewed, _}, 2_000
    assert_receive {:result, %{id: id, score: 1.0}}, 3_000
    assert_receive {:exporting, exporter, ^id}

    rotated = Keyword.put(opts, :grading_backend, {:durable, ctx.jobs, future_expiry() + 5_000})
    concurrent = start_supervised!({Online, rotated}, id: :concurrent)
    assert {:ok, :enqueued} = Online.offer(Online.handle(concurrent), terminal)
    await_seen(concurrent)
    refute_received {:result, _}
    refute_received {:exporting, _, _}
    refute_received {:delivery, _}

    Process.exit(exporter, :kill)
    assert_receive {:delivery, %{id: ^id, status: :delivery_unconfirmed}}, 2_000
    refute_received {:discard, _}
    assert export_state(ctx.jobs, job) == "sending"
    stop_supervised!(:first)
    stop_supervised!(:concurrent)

    restarted = start_supervised!({Online, opts}, id: :restarted)
    assert {:ok, :enqueued} = Online.offer(Online.handle(restarted), terminal)
    await_seen(restarted)
    assert [[^args]] = admitted(ctx.namespace)
    refute_received {:reviewed, _}
    refute_received {:result, _}
    refute_received {:exporting, _, _}
    refute_received {:delivery, _}
  end

  for delay <- [0, 3] do
    @claim_delay delay

    test "a failed export claim emits one discard and remembers the sample (delay=#{delay})",
         ctx do
      owner = self()

      opts =
        Keyword.merge(options(ctx),
          timeout_ms: 1_000,
          otel: fn _ -> send(owner, :export_attempted) end
        )

      pid = start_supervised!({Online, opts})
      queue = Online.handle(pid)
      agent = ExAgent.new(model: %Test{label: "confirmed"})
      {:ok, %{run_id: run_id}} = result = ExAgent.run(agent, "task")
      terminal = {:run, result}
      assert {:ok, :enqueued} = Online.offer(queue, terminal)
      assert [[%{"job_id" => job} = args]] = admitted(ctx.namespace)
      refuse_export_claim(ctx.jobs, job, @claim_delay)
      assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
      assert {:ok, %{status: :succeeded}} = Durable.status(ctx.jobs, job)

      assert_receive {:discard, %{reason: :delivery_unconfirmed, run_id: ^run_id, source: "run"}},
                     4_000

      await_seen(pid)
      assert {:ok, :duplicate} = Online.offer(queue, terminal)
      assert [[^args]] = admitted(ctx.namespace)
      assert is_nil(export_state(ctx.jobs, job))
      refute_received {:discard, _}
      refute_received {:result, _}
      refute_received {:delivery, _}
      refute_received :export_attempted
    end
  end

  defp refuse_export_claim(jobs, id, delay) do
    name = "refuse_eval_export_#{System.unique_integer([:positive])}"

    TestRepo.query!("""
    CREATE FUNCTION #{name}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM pg_sleep(#{delay});
      RAISE EXCEPTION 'export claim refused';
    END
    $$
    """)

    TestRepo.query!("""
    CREATE TRIGGER #{name} BEFORE UPDATE OF result_export ON exagent_jobs
    FOR EACH ROW WHEN (NEW.scope = '#{jobs.scope}' AND NEW.id = '#{id}')
    EXECUTE FUNCTION #{name}()
    """)

    on_exit(fn ->
      TestRepo.query!("DROP TRIGGER #{name} ON exagent_jobs")
      TestRepo.query!("DROP FUNCTION #{name}()")
    end)
  end

  test "the jobs migration installs the export marker and reservation index on existing rows",
       ctx do
    id = Durable.new_id()
    definition = %{"id" => "judge", "version" => "v1"}

    assert {:ok, :done} =
             TestRepo.transaction(fn ->
               TestRepo.query!("""
               CREATE TEMP TABLE exagent_jobs
               (LIKE public.exagent_jobs INCLUDING DEFAULTS INCLUDING CONSTRAINTS,
                PRIMARY KEY (scope, id))
               ON COMMIT DROP
               """)

               TestRepo.query!("SET LOCAL search_path TO pg_temp, public")
               TestRepo.query!(Durable.migration_sql())
               assert {:ok, ^id} = Durable.start(ctx.jobs, id, definition, "legacy prompt")

               TestRepo.query!("ALTER TABLE exagent_jobs DROP COLUMN result_export")
               TestRepo.query!("DROP INDEX pg_temp.exagent_jobs_scope_nonce")
               assert {:ok, %{status: :queued} = original} = Durable.status(ctx.jobs, id)

               for _ <- 1..2, do: TestRepo.query!(Durable.migration_sql())

               assert [[true]] =
                        TestRepo.query!(
                          "SELECT to_regclass('pg_temp.exagent_jobs_scope_nonce') IS NOT NULL"
                        ).rows

               assert {:ok, ^original} = Durable.status(ctx.jobs, id)
               assert export_state(ctx.jobs, id) == nil
               assert {:ok, ^id} = Durable.start(ctx.jobs, id, definition, "legacy prompt")
               :done
             end)
  end

  test "a timed-out admission reads the committed reservation under a different deadline", ctx do
    terminal = {:run, ExAgent.run(ExAgent.new(model: %Test{label: "ok"}), "task")}
    opts = options(ctx)
    first = start_supervised!({Online, opts}, id: :first)

    assert {:ok, :enqueued} =
             Online.offer(Online.handle(first), terminal, content: %{output: "ok"})

    assert [[%{"job_id" => job} = args]] = admitted(ctx.namespace)
    stop_supervised!(:first)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    assert_receive {:reviewed, _}
    assert export_state(ctx.jobs, job) == nil

    rotated =
      Keyword.merge(opts,
        grading_backend: {:durable, ctx.jobs, future_expiry() + 5_000},
        timeout_ms: 300
      )

    collector = start_supervised!({Online, rotated}, id: :rotated)

    assert {:ok, :done} =
             TestRepo.transact(fn ->
               TestRepo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
                 ctx.jobs.scope
               ])

               assert {:ok, :enqueued} = Online.offer(Online.handle(collector), terminal)
               assert_receive {:result, %{label: "pass"}}, 3_000
               assert [[^args]] = admitted(ctx.namespace)
               {:ok, :done}
             end)

    await_seen(collector)
    assert export_state(ctx.jobs, job) == "dispatched"
    refute_received {:reviewed, _}
  end

  test "legacy reservations with overlapping deadlines preserve any committed export claim",
       ctx do
    assert {:ok, %{run_id: run_id}} =
             outcome = ExAgent.run(ExAgent.new(model: %Test{label: "ok"}), "task")

    ref = %{"id" => "judge", "version" => "v1"}

    <<nonce::binary-size(16), _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary({ctx.namespace, run_id, "judge", "v1"}))

    sample = %{
      scope: ctx.namespace,
      run_id: run_id,
      source: "run",
      status: "succeeded",
      content: %{output: "ok"},
      tools: [],
      tools_complete: false,
      trace: nil,
      response_id: nil
    }

    prompt = Jason.encode!(%{sample: sample})
    expiry = future_expiry()
    first = Durable.stable_id(nonce, expiry)
    later = Durable.stable_id(nonce, expiry + 500)
    for id <- [first, later], do: assert({:ok, ^id} = Durable.start(ctx.jobs, id, ref, prompt))

    assert %{success: 2} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    assert_receive {:reviewed, _}
    assert_receive {:reviewed, _}
    assert {:ok, :claimed} = Durable.claim_result_export(ctx.jobs, later)

    opts = Keyword.put(options(ctx), :grading_backend, {:durable, ctx.jobs, expiry + 1_000})
    collector = start_supervised!({Online, opts})
    assert {:ok, :enqueued} = Online.offer(Online.handle(collector), {:run, outcome})
    await_seen(collector)

    assert Enum.sort(for [%{"job_id" => id}] <- admitted(ctx.namespace), do: id) ==
             Enum.sort([first, later])

    refute_received {:result, _}
    assert export_state(ctx.jobs, first) == nil
    assert export_state(ctx.jobs, later) == "sending"
  end

  test "a raw transport reply cannot acknowledge a durable export", ctx do
    owner = self()

    opts =
      Keyword.put(options(ctx), :otel, fn body ->
        send(owner, {:exporting, log_id(body)})
        {:ok, %{status: 503}}
      end)

    agent = ExAgent.new(model: %Test{label: "confirmed"})
    terminal = {:run, ExAgent.run(agent, "task")}
    collector = start_supervised!({Online, opts}, id: :first)

    assert {:ok, :enqueued} =
             Online.offer(Online.handle(collector), terminal, content: %{output: "ok"})

    assert [[%{"job_id" => job}]] = admitted(ctx.namespace)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    assert_receive {:result, %{id: id, score: 1.0}}, 3_000
    assert_receive {:exporting, ^id}
    assert_receive {:delivery, %{id: ^id, status: :delivery_unconfirmed}}
    refute_received {:discard, _}
    assert export_state(ctx.jobs, job) == "sending"

    restarted = start_supervised!({Online, opts}, id: :restarted)
    assert {:ok, :enqueued} = Online.offer(Online.handle(restarted), terminal)
    await_seen(restarted)
    refute_received {:result, _}
    refute_received {:exporting, _}
    refute_received {:delivery, _}
  end

  test "two source workers use their authorized C7 partitions and a shared grading scope", ctx do
    ref = %{"id" => "source", "version" => "1"}

    origins =
      for worker <- [SourceA, SourceB] do
        source = Durable.new(worker, ctx.namespace, oban: @oban)
        id = Durable.new_id()
        assert {:ok, ^id} = Durable.start(source, id, ref, "{}")
        {Durable.store(source), id}
      end

    assert %{success: 2} = Oban.drain_queue(@oban, queue: :exagent_eval_source)

    [{store_a, receipt_a}, {store_b, receipt_b}] =
      for {store, id} <- origins do
        assert {:ok, %{status: :completed, record: record}} =
                 Continuation.get(store, id, diagnostics: true)

        {store, record |> Record.runtime_reference(id) |> Map.put(:namespace, store.namespace)}
      end

    refute store_a.namespace == store_b.namespace
    refute store_a.namespace == ctx.namespace

    assert_raise ArgumentError, ~r/grading_backend/, fn ->
      Online.start_link(Keyword.merge(options(ctx), scope: store_a.namespace, store: store_a))
    end

    for {{store, receipt}, elsewhere} <- [
          {{store_a, receipt_a}, receipt_b},
          {{store_b, receipt_b}, receipt_a}
        ] do
      opts = Keyword.put(options(ctx), :store, store)
      collector = start_supervised!({Online, opts}, id: store.namespace)
      queue = Online.handle(collector)

      assert {:error, :scope_mismatch} = Online.offer(queue, {:continuation, elsewhere})

      assert {:ok, :enqueued} =
               Online.offer(queue, {:continuation, receipt}, content: %{output: "ok"})

      assert %{success: 1} = drain_grades()

      run_id = receipt.run_id
      scope = ctx.namespace

      assert_receive {:result,
                      %{scope: ^scope, source: "continuation", run_id: ^run_id, label: "pass"}},
                     3_000
    end
  end

  defp start_oban do
    start_supervised!({Oban, name: @oban, repo: TestRepo, prefix: @prefix, testing: :manual},
      id: :oban
    )
  end

  defp options(ctx) do
    [
      scope: ctx.namespace,
      evaluator: ctx.evaluator,
      version: "v1",
      sample_rate: 1.0,
      capacity: 1,
      content: true,
      grading_backend: {:durable, ctx.jobs, future_expiry()}
    ]
  end

  defp future_expiry, do: System.system_time(:millisecond) + 15_000

  defp drain_grades(attempts \\ 50)
  defp drain_grades(0), do: flunk("grading job was not admitted")

  defp drain_grades(attempts) do
    case Oban.drain_queue(@oban, queue: :exagent_eval_test) do
      %{success: 0, failure: 0} ->
        Process.sleep(20)
        drain_grades(attempts - 1)

      stats ->
        stats
    end
  end

  defp log_id(%{"resourceLogs" => [%{"scopeLogs" => [%{"logRecords" => [log]}]}]}) do
    Enum.find_value(log["attributes"], fn
      %{"key" => "exagent.evaluation.id", "value" => %{"stringValue" => id}} -> id
      _ -> nil
    end)
  end

  defp await_seen(pid), do: await_seen(pid, System.monotonic_time(:millisecond) + 2_000)

  defp await_seen(pid, deadline) do
    unless :sys.get_state(pid).seen_count == 1 do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(10)
      await_seen(pid, deadline)
    end
  end

  defp export_state(jobs, id) do
    assert [[state]] =
             TestRepo.query!("SELECT result_export FROM exagent_jobs WHERE scope=$1 AND id=$2", [
               jobs.scope,
               id
             ]).rows

    state
  end

  defp source_config(store) do
    ref = %{"id" => "source", "version" => "1"}

    %{
      id: "source-conversation",
      store: store,
      durability: :durable,
      lease_ms: 60_000,
      expires_at: nil,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp admitted(namespace, attempts \\ 50)
  defp admitted(_, 0), do: []

  defp admitted(namespace, attempts) do
    sql = "SELECT args FROM exagent_eval_oban.oban_jobs WHERE args->>'namespace'=$1"

    case TestRepo.query!(sql, [namespace]).rows do
      [] ->
        Process.sleep(20)
        admitted(namespace, attempts - 1)

      rows ->
        rows
    end
  end
end
