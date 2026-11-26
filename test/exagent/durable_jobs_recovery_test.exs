defmodule ExAgent.DurableJobsRecoveryTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Jobs.Durable, Store, TestRepo}
  alias ExAgent.Test.DurableJobCluster, as: Cluster

  @moduletag :postgres
  @modes ~w(read repeat-read write changed manual unknown denied model retry-model unsafe checkpoint)

  for {worker, layout} <- [{Cluster.Inline, :inline}, {Cluster.Segmented, :segmented}] do
    @tag worker: worker
    @tag layout: layout
    test "#{layout} jobs follow the policy after Lifeline rescues deliveries from a dead node",
         %{worker: worker, layout: layout} do
      Cluster.migrate!()

      if layout == :segmented do
        for sql <- Store.Postgres.migration_sql(:up, version: 3), do: TestRepo.query!(sql)
      end

      peer = start_peer()
      assert :ok = call(peer, :code, :add_paths, [:code.get_path()])
      assert :ok = call(peer, Cluster, :start_owner, [TestRepo.config()[:port]])

      wave = Base.url_encode64(:crypto.strong_rand_bytes(12))

      jobs =
        Map.new(@modes, fn mode ->
          namespace = wave <> "-" <> mode
          ref = %{"id" => mode, "version" => "1"}
          id = call(peer, Cluster, :submit, [worker, namespace, ref])
          on_exit(fn -> Cluster.cleanup(namespace, id) end)
          {mode, {namespace, id}}
        end)

      await(fn ->
        Enum.all?(jobs, fn {mode, {namespace, _}} ->
          case Cluster.effects(namespace) do
            [["request", nil, "owner"], ["guard", nil, "owner"]] -> mode == "checkpoint"
            [[_, _, "owner"]] -> mode != "checkpoint"
            _ -> false
          end
        end)
      end)

      {read_ns, read_id} = jobs["read"]
      assert {:snooze, 5} = call(peer, Cluster, :duplicate_delivery, [worker, read_ns, read_id])
      assert [["dispatch", _, "owner"]] = Cluster.effects(read_ns)

      assert :ok = :peer.stop(peer)

      originals =
        Map.new(jobs, fn {mode, {namespace, _}} ->
          assert [[delivery, "executing", _]] = Cluster.deliveries(namespace)
          {mode, delivery}
        end)

      attach_lifeline()
      attach_policy()
      start_supervised!({Oban, Cluster.oban_opts(:survivor)})

      await(fn ->
        Enum.all?(jobs, fn {mode, {namespace, _}} ->
          delivery = originals[mode]
          match?([[^delivery, "completed", _]], Cluster.deliveries(namespace))
        end)
      end)

      rescued = collect_rescues(MapSet.new(Map.values(originals)))
      assert rescued == MapSet.new(Map.values(originals))

      rows = Map.new(jobs, fn {mode, {ns, id}} -> {mode, {Cluster.handle(worker, ns), id}} end)

      assert %{status: :succeeded, result: "from survivor"} = status(rows, "read")
      assert %{status: :succeeded, result: "confirmed by lookup"} = status(rows, "write")
      assert %{status: :cancelled, notification: "disabled"} = status(rows, "model")
      assert %{status: :succeeded, result: "from survivor"} = status(rows, "retry-model")

      assert %{status: :succeeded, result: "accepted before node loss"} =
               status(rows, "checkpoint")

      for mode <- ~w(repeat-read changed manual unknown denied unsafe) do
        assert %{status: :recovery_required, notification: "pending"} = status(rows, mode)
      end

      assert [["dispatch", read_key, "owner"], ["dispatch", read_key, "survivor"]] =
               actions(jobs, "read", "dispatch")

      assert [["dispatch", repeated_key, "owner"], ["dispatch", repeated_key, "survivor"]] =
               actions(jobs, "repeat-read", "dispatch")

      assert [["dispatch", write_key, "owner"]] = actions(jobs, "write", "dispatch")
      assert [["lookup", ^write_key, "survivor"]] = actions(jobs, "write", "lookup")
      assert [["dispatch", unknown_key, "owner"]] = actions(jobs, "unknown", "dispatch")
      assert [["lookup", ^unknown_key, "survivor"]] = actions(jobs, "unknown", "lookup")
      assert [["dispatch", _, "owner"]] = actions(jobs, "changed", "dispatch")
      assert [] = actions(jobs, "changed", "lookup")
      assert [["dispatch", _, "owner"]] = actions(jobs, "manual", "dispatch")
      assert [["dispatch", _, "owner"]] = actions(jobs, "denied", "dispatch")
      assert [] = actions(jobs, "denied", "lookup")
      assert [["reconcile_tool", nil, "survivor"]] = actions(jobs, "denied", "reconcile_tool")
      assert [["request", nil, "owner"]] = actions(jobs, "model", "request")

      assert [["request", nil, "owner"], ["request", nil, "survivor"]] =
               actions(jobs, "retry-model", "request")

      assert [["instructions", nil, "owner"]] = actions(jobs, "unsafe", "instructions")
      assert [] = actions(jobs, "unsafe", "recover")
      assert [["request", nil, "owner"]] = actions(jobs, "checkpoint", "request")

      assert %{status: :cancelled, effects: [%{kind: :model, state: :uncertain}]} =
               journal(rows, "model")

      assert %{status: :completed, historical_uncertainty: %{count: 1}} = journal(rows, "read")

      assert %{status: :completed, historical_uncertainty: %{count: 1}} =
               journal(rows, "retry-model")

      assert %{status: :uncertain} = journal(rows, "unknown")
      assert %{status: :claimed, effects: []} = journal(rows, "unsafe")

      assert_receive {:policy_decision, %{count: 1}, metadata}
      assert metadata == %{operation: :decide, status: :left}

      {handle, id} = rows["write"]
      assert {:ok, key} = ExAgent.RuntimeIdentity.key(handle.scope, :agent, id)

      assert [[body]] =
               TestRepo.query!(
                 "SELECT data FROM exagent_snapshots WHERE key = $1",
                 ["agent:" <> key],
                 log: false
               ).rows

      assert Store.Postgres.Segments.manifest?(body) == (layout == :segmented)
    end
  end

  defp status(rows, mode) do
    {jobs, id} = rows[mode]
    assert {:ok, status} = Durable.status(jobs, id)
    status
  end

  defp journal(rows, mode) do
    {jobs, id} = rows[mode]
    assert {:ok, run} = Continuation.get(Durable.store(jobs), id)
    run
  end

  defp actions(jobs, mode, action) do
    {namespace, _} = jobs[mode]
    Enum.filter(Cluster.effects(namespace), &(hd(&1) == action))
  end

  defp start_peer do
    opts = %{
      name: :peer.random_name(~c"exagent_job_owner"),
      host: ~c"localhost",
      longnames: false,
      connection: :standard_io,
      args: [~c"+S", ~c"2:2", ~c"-kernel", ~c"inet_dist_use_interface", ~c"{127,0,0,1}"],
      wait_boot: 15_000
    }

    assert {:ok, peer, _node} =
             start_supervised(%{
               id: make_ref(),
               start: {:peer, :start_link, [opts]},
               restart: :temporary
             })

    peer
  end

  defp call(peer, module, fun, args), do: :peer.call(peer, module, fun, args, 15_000)

  defp attach_lifeline do
    id = make_ref()
    on_exit(fn -> :telemetry.detach(id) end)

    :ok = :telemetry.attach(id, [:oban, :plugin, :stop], &__MODULE__.lifeline/4, self())
  end

  def lifeline(_, _, %{plugin: Oban.Lifeline, rescued_jobs: [_ | _] = jobs}, owner),
    do: send(owner, {:rescued, Enum.map(jobs, & &1.id)})

  def lifeline(_, _, _, _), do: :ok

  defp attach_policy do
    id = make_ref()
    on_exit(fn -> :telemetry.detach(id) end)

    :ok =
      :telemetry.attach(id, [:exagent, :continuation, :recovery], &__MODULE__.policy/4, self())
  end

  def policy(_, counts, %{status: :left} = metadata, owner),
    do: send(owner, {:policy_decision, counts, metadata})

  def policy(_, _, _, _), do: :ok

  defp collect_rescues(needed, seen \\ MapSet.new()) do
    if MapSet.subset?(needed, seen) do
      MapSet.intersection(needed, seen)
    else
      assert_receive {:rescued, ids}, 1_000
      collect_rescues(needed, Enum.reduce(ids, seen, &MapSet.put(&2, &1)))
    end
  end

  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 15_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) >= deadline -> flunk("condition never held")
      true -> Process.sleep(30) && await(fun, deadline)
    end
  end
end
