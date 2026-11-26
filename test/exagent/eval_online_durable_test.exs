defmodule ExAgent.EvalOnlineDurableTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Eval, Store, TestRepo}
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
      Online.Durable.resolve(namespace, ref, evaluator, policy, content: true)
    end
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
    restarted = start_supervised!({Online, opts}, id: :restarted)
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

    concurrent = start_supervised!({Online, opts}, id: :concurrent)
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

  test "the jobs migration installs the export marker on an existing admission", ctx do
    id = Durable.new_id()
    definition = %{"id" => "judge", "version" => "v1"}

    assert {:ok, :done} =
             TestRepo.transaction(fn ->
               TestRepo.query!("""
               CREATE TEMP TABLE exagent_jobs (LIKE public.exagent_jobs INCLUDING ALL)
               ON COMMIT DROP
               """)

               TestRepo.query!("SET LOCAL search_path TO pg_temp, public")
               TestRepo.query!("ALTER TABLE exagent_jobs DROP COLUMN result_export")
               assert {:ok, ^id} = Durable.start(ctx.jobs, id, definition, "legacy prompt")
               assert {:ok, %{status: :queued} = original} = Durable.status(ctx.jobs, id)

               for _ <- 1..2, do: TestRepo.query!(Durable.migration_sql())

               assert {:ok, ^original} = Durable.status(ctx.jobs, id)
               assert export_state(ctx.jobs, id) == nil
               assert {:ok, ^id} = Durable.start(ctx.jobs, id, definition, "legacy prompt")
               :done
             end)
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
      delivery: {:durable, ctx.jobs, System.system_time(:millisecond) + 15_000}
    ]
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
