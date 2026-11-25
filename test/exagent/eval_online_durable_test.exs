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

    start_supervised!({Oban, name: @oban, repo: TestRepo, prefix: @prefix, testing: :manual})
    jobs = Durable.new(Worker, namespace, oban: @oban)

    handler = {__MODULE__, namespace}

    :ok =
      :telemetry.attach_many(
        handler,
        [@result, @discard],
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

  test "restarts with an admitted job, deduplicates starts and publishes its confirmed grade",
       ctx do
    expires = System.system_time(:millisecond) + 15_000
    store = Store.scoped({Store.Postgres, TestRepo}, ctx.namespace)

    opts = [
      scope: ctx.namespace,
      evaluator: ctx.evaluator,
      version: "v1",
      sample_rate: 1.0,
      capacity: 1,
      content: true,
      store: store,
      delivery: {:durable, ctx.jobs, expires}
    ]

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
    queue = start_supervised!({Online, opts}, id: :second) |> Online.handle()
    assert {:ok, :enqueued} = Online.offer(queue, {:run, ExAgent.run(agent, "other-run")})
    assert_receive {:discard, %{reason: :full}}, 1_000
    assert [[^args]] = admitted(ctx.namespace)

    stop_supervised!(:second)
    queue = start_supervised!({Online, opts}, id: :recovered) |> Online.handle()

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
                      source: "continuation",
                      run_id: ^run_id,
                      score: 1.0,
                      label: "pass",
                      grading: %{"requests" => 1}
                    }},
                   3_000

    assert {:ok, %{status: :succeeded}} = Durable.status(ctx.jobs, job)
    assert [[^args]] = admitted(ctx.namespace)

    assert {:ok, ^job} = Durable.wake(ctx.jobs, job)
    assert %{success: 1} = Oban.drain_queue(@oban, queue: :exagent_eval_test)
    refute_receive {:reviewed, _}
    refute_receive {:result, _}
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
