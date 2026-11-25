defmodule ExAgent.DurableJobsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Jobs.Durable, Permissions, Server, TestRepo, Tool}
  alias ExAgent.Message.Part.ToolCall
  @prefix "exagent_oban_test"
  @oban __MODULE__.Oban
  @ref %{"id" => "extract", "version" => "1"}

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: "exagent_oban_test")
  end

  defmodule Worker do
    use ExAgent.Jobs.Durable, queue: :exagent_durable_test, max_attempts: 5
    @impl ExAgent.Jobs.Durable
    def resolve(ns, ref) do
      %{owner: owner, mode: mode} = Agent.get(ExAgent.DurableJobsTest.Host, &Map.fetch!(&1, ns))
      send(owner, :resolved)
      call = %ToolCall{tool_name: "count", tool_call_id: "call-1", args: %{}}

      tool =
        Tool.new(
          name: "count",
          takes_ctx: false,
          parameters_json_schema: %{"type" => "object", "properties" => %{}},
          call: fn _ ->
            send(owner, :effect)
            if mode == :hold, do: receive(do: (:release_tool -> :ok))
            if mode == :unknown, do: {:unknown, :lost_ack}, else: "confirmed"
          end
        )

      agent =
        ExAgent.new(
          model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]},
          tools: [tool]
        )

      codec = %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => n} -> {:ok, %{m | index: n}} end
      }

      opts = if mode == :approve, do: [permissions: Permissions.new!(default: :ask)], else: []

      if mode == :tool,
        do: Durable.tool(ref, tool, ref),
        else:
          {:ok, agent, %{definition: ref, policy: ref, model_ref: ref, model_codec: codec}, opts}
    end

    @impl ExAgent.Jobs.Durable
    def server(ns, _id), do: Agent.get(ExAgent.DurableJobsTest.Host, &Map.fetch!(&1, ns).server)
  end

  test "IDs carry a fixed deadline and reject invalid TTLs before IO" do
    for n <- [-1, 0, nil, 4_294_967_296],
        do: assert_raise(ArgumentError, fn -> Durable.new_id(n) end)

    id = Durable.new_id()
    refute id == Durable.new_id()
    assert {:error, :invalid_record_key} = Durable.status(nil, "bad")
    assert {:error, :invalid_record_key} = Durable.wait(nil, "bad", 0)
    assert_raise ArgumentError, fn -> Durable.wait(nil, "bad", -1) end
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
                   fn _, _ ->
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

        rows =
          TestRepo.query!("DELETE FROM exagent_jobs WHERE scope = $1 RETURNING id", [h.scope]).rows

        for [id] <- rows do
          {:ok, key} = ExAgent.RuntimeIdentity.key(h.scope, :agent, id)
          TestRepo.query!("DELETE FROM exagent_snapshots WHERE key = $1", ["agent:" <> key])
        end
      end)

      %{h: h, ns: ns, oban_opts: oban_opts}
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

      assert {:ok, %{status: :queued}} = Durable.wait(c.h, id, 0)

      assert [[%{"namespace" => _, "job_id" => ^id} = args]] =
               TestRepo.query!(
                 "SELECT args FROM exagent_oban_test.oban_jobs WHERE args->>'namespace'=$1",
                 [c.ns]
               ).rows

      assert map_size(args) == 2

      stop_supervised!(@oban)
      start_supervised!({Oban, c.oban_opts}, id: @oban)
      waiter = Task.async(fn -> Durable.wait(c.h, id, 10_000) end)
      assert %{success: 1} = drain()
      assert {:ok, %{status: :succeeded, result: "done"}} = Task.await(waiter)
      assert_receive :effect
      assert_receive :notified
      assert_receive :resolved
      assert {:ok, %{notification: "admitted"}} = Durable.status(c.h, id)
      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      refute_received :resolved
      refute_received :effect
      refute_received :notified
      [status, wait] = Durable.tools(c.h, max_wait_seconds: 1)
      assert status.name == "job_status" and wait.name == "wait_job"
      assert %{"result" => "done"} = wait.call.(%{"job_id" => id, "seconds" => 1})
      other = Durable.new(Worker, "another-tenant", oban: @oban)
      assert {:error, :not_found} = Durable.status(other, id)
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
      {:ok, run} = Continuation.get(store, id)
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

    test "an approved delivery resumes the same budget and effects", c do
      mode(c, :approve)
      id = Durable.new_id()
      assert {:ok, ^id} = Durable.start(c.h, id, @ref, "review", active_time_limit_ms: 15_000)
      drain()
      assert {:ok, %{status: :pending}} = Durable.status(c.h, id)
      refute_received :effect
      store = Durable.store(c.h)
      {:ok, run} = Continuation.get(store, id)
      assert %{"limit_ms" => 15_000} = get_in(run.record, ~w(execution progress active_budget))
      {:ok, [item]} = Continuation.pending(store, id)

      assert {:ok, _} =
               Continuation.decide(store, item, :approve,
                 actor: :operator,
                 authorize: fn :operator, :approve, _ -> {:ok, "reviewer"} end
               )

      {:ok, ^id} = Durable.wake(c.h, id)
      drain()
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

    test "lost initial checkpoint and lost Server ACK remain fenced", c do
      id = Durable.new_id()
      {:ok, ^id} = Durable.start(c.h, id, @ref, "start")
      # Crash after reserving first delivery and before C7 creates its record.
      TestRepo.query!(
        "UPDATE exagent_jobs SET phase='started', starting_until=0 WHERE scope=$1 AND id=$2",
        [c.h.scope, id]
      )

      assert %{success: 1} = drain()
      assert {:ok, %{status: :recovery_required}} = Durable.status(c.h, id)
      refute_received :effect
      assert :ok = Durable.retire_start(c.h, id)
      owner = self()

      receiver =
        spawn(fn ->
          receive do
            {:"$gen_call", _, _msg} -> send(owner, :notice_sent)
          end
        end)

      Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :server], receiver))
      {:ok, ^id} = Durable.wake(c.h, id)
      drain()
      assert_receive :notice_sent

      assert {:ok, %{status: :cancelled, notification: "unconfirmed"}} =
               Durable.status(c.h, id)

      {:ok, ^id} = Durable.wake(c.h, id)
      assert %{success: 1} = drain()
      assert :ok = Durable.reconcile_notice(c.h, id, :admitted)
      assert {:error, :conflict} = Durable.reconcile_notice(c.h, id, :abandon)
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
  end

  defp mode(c, value), do: Agent.update(__MODULE__.Host, &put_in(&1, [c.ns, :mode], value))
  defp drain, do: Oban.drain_queue(@oban, queue: :exagent_durable_test)
end
