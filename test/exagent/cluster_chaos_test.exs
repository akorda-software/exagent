defmodule ExAgent.ClusterChaosTest do
  use ExUnit.Case, async: false

  import ExAgent.Test.ClusterChaos, only: [call: 3, call: 4, call: 5, rpc: 3, rpc: 4]

  alias ExAgent.{Continuation, Jobs.Durable, Server, Store}
  alias ExAgent.Continuation.{DeferredCall, Lease, Recovery}
  alias ExAgent.Test.ClusterChaos, as: Cluster
  alias ExAgent.Test.ClusterChaos.{History, Workload}

  @moduletag :cluster_chaos
  @moduletag :capture_log
  @moduletag timeout: 300_000
  @timeout 30_000
  @id "conversation"
  @faults [:partition, :pause, :skew, :kill, :recover]

  setup_all do
    socket = Cluster.private_database!()
    start_supervised!({Cluster.Repo, Cluster.repo_options(socket)})
    Cluster.migrate!()
    %{socket: socket}
  end

  test "seeded operations and faults preserve the SQL history invariants", %{socket: socket} do
    seed = ExUnit.configuration()[:seed]
    rounds = System.get_env("EXAGENT_CHAOS_ROUNDS", "1") |> String.to_integer()
    assert rounds in 1..12

    for case_seed <- seed..(seed + rounds - 1) do
      Cluster.reset_clock!()
      cursor = History.cursor()
      plan = Workload.plan(case_seed)
      History.record(:trial, %{seed: case_seed, plan: plan})

      IO.puts(
        "Cluster chaos seed=#{case_seed} steps=#{inspect(plan.steps)} skew_hours=#{plan.hours}"
      )

      try do
        scenario(socket, case_seed, plan)
        events = History.events(cursor)
        assert :ok = History.verify(events)
        assert_history_coverage(events, case_seed)
      after
        History.save!(History.events(cursor), case_seed)
      end
    end
  end

  test "a delegated write stays uncertain after its worker dies under a live owner",
       %{socket: socket} do
    delegated_pause(socket, :worker)
  end

  test "a delegated write is recovered after its owner VM dies without acknowledging it",
       %{socket: socket} do
    delegated_pause(socket, :node)
  end

  defp delegated_pause(socket, loss) do
    Cluster.reset_clock!()
    namespace = "chaos-nested-#{loss}"
    id = "nested"
    key = {namespace, id}
    store = Cluster.store(namespace, true)
    old = peer("nested_owner", socket)
    replacement = peer("nested_replacement", socket)
    survivor = if loss == :node, do: peer("nested_survivor", socket), else: replacement

    try do
      assert :ok = call(old, Cluster, :hold_nested_pause, [namespace])
      assert {:ok, server} = call(old, Cluster, :activate, [key])
      assert {:ok, %{run_id: root}} = call(old, Server, :send_message, [server, "go"])

      await("the checkpointed child pause before the root pause", fn ->
        Enum.any?(Cluster.observations(namespace), &match?(["child_pause", _, _], &1))
      end)

      claimed = record(store, id)
      assert claimed["execution"]["state"] == "claimed"

      assert [{child, %{"status" => "paused"}}] =
               Enum.to_list(get_in(claimed, ~w(execution progress runtime children)))

      assert :ok = call(old, Cluster, :kill_nested_worker, [namespace, "child_pause"])
      assert :ok = Cluster.clock_jump()

      assert {:ok, %{status: :pending, pending: 1}} =
               Continuation.recover(store, id, nested_admin(claimed, "recover-deferred"))

      assert {:ok,
              [%DeferredCall{run_id: ^child, delegation_path: [%{parent_run_id: ^root}]} = call]} =
               Continuation.pending(store, id)

      assert {:ok, %{status: :approved, continuation: ready}} =
               call(old, Cluster, :supply_nested, [namespace, call])

      halt_peer(old)

      assert {:ok, _} = call(replacement, Cluster, :activate, [key])
      interrupt_publish(loss, replacement, key, ready, store)

      assert {:ok, %{status: :uncertain, continuation: nil, effects: effects, record: uncertain}} =
               Continuation.get(store, id, diagnostics: true)

      assert [%{effect_id: effect_id, run_id: ^child, tool_name: "publish", state: :uncertain}] =
               Enum.filter(effects, &(&1.state == :uncertain))

      assert {:ok, %{status: :ready, continuation: reconciled}} =
               Continuation.reconcile(
                 store,
                 id,
                 effect_id,
                 %{"status" => "succeeded", "data" => "published"},
                 nested_admin(uncertain, "reconcile-publish")
               )

      if loss == :node do
        assert {:ok, _} = call(survivor, Cluster, :activate, [key])
      end

      assert {:ok, %{status: :succeeded, run_id: ^root, output: "root done"}} =
               call(survivor, Cluster, :resume, [key, reconciled])

      assert Enum.map(Cluster.observations(namespace), &hd/1) ==
               ["root_write", "child_write", "defer", "child_pause", "publish"]

      assert {:ok, %{status: :completed, pending: 0}} = Continuation.get(store, id)
    after
      [old, replacement, survivor] |> Enum.uniq() |> Enum.each(&stop/1)
      Cluster.reset_clock!()
    end
  end

  defp interrupt_publish(:worker, peer, {namespace, id} = key, ready, store) do
    resuming = Task.async(fn -> call(peer, Cluster, :resume, [key, ready]) end)
    await_publish(namespace)
    assert :ok = call(peer, Cluster, :kill_nested_worker, [namespace, "publish"])
    assert {:error, _} = Task.await(resuming, @timeout)

    # The live Writer observes the kill and can release the drained claim.
    interrupted = record(store, id)
    assert %{"state" => "uncertain", "lease_until" => nil} = interrupted["execution"]

    assert Enum.any?(interrupted["receipts"], fn {_, r} ->
             r["operation"] == "tool_interrupted"
           end)

    assert {:error, :invalid_transition} =
             Continuation.recover(store, id, nested_admin(interrupted, "recover-released"))

    assert ^interrupted = record(store, id)
  end

  defp interrupt_publish(:node, peer, {namespace, id} = key, ready, store) do
    # No caller can receive a reply when we halt the VM inside the effect.
    assert :ok = :peer.cast(peer.control, Cluster, :resume, [key, ready])
    await_publish(namespace)
    halt_peer(peer)
    interrupted = record(store, id)
    assert interrupted["execution"]["state"] == "claimed"
    assert {:ok, %{status: :executing, continuation: nil}} = Continuation.get(store, id)

    assert {:error, :invalid_transition} =
             Continuation.recover(store, id, nested_admin(interrupted, "recover-too-early"))

    assert :ok = Cluster.clock_jump()

    assert {:ok, %{status: :uncertain, continuation: nil}} =
             Continuation.recover(store, id, nested_admin(interrupted, "recover-publish"))
  end

  defp await_publish(namespace) do
    await("the admitted child publish", fn ->
      Enum.any?(Cluster.observations(namespace), &match?(["publish", _, _], &1))
    end)
  end

  defp halt_peer(peer) do
    ref = Process.monitor(peer.control)
    assert :ok = :peer.cast(peer.control, :erlang, :halt, [137])
    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout
  end

  defp nested_admin(record, operation) do
    [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: operation
    ] ++ Cluster.authorization()
  end

  defp assert_history_coverage(events, seed) do
    calls = for %{"kind" => "call", "seq" => seq} <- events, do: seq
    acks = for %{"kind" => "ack", "call" => seq} <- events, do: seq
    assert calls == Enum.sort(acks)
    assert Enum.any?(events, &match?(%{"kind" => "tombstone", "phase" => "sealed"}, &1))

    timer = History.subject("chaos-#{seed}-timer", "timer")

    assert [_ | _] = deliveries = Enum.filter(events, &(&1["kind"] == "timer_delivery"))
    assert Enum.all?(deliveries, &(&1["subject"] == timer))

    assert deliveries |> Enum.map(&{&1["record_id"], &1["revision"]}) |> Enum.uniq() |> length() ==
             1

    for {suffix, id} <- [{"review", "reviewed"}, {"flow", "flow"}] do
      namespace = "chaos-#{seed}-#{suffix}"
      subject = History.subject(namespace, id)
      {:ok, encoded} = ExAgent.RuntimeIdentity.key(namespace, :agent, id)
      marker = "retention_subject:" <> ExAgent.Retention.Subject.key(encoded)

      assert Enum.any?(
               events,
               &match?(%{"kind" => "tombstone", "phase" => "sealed", "key" => ^marker}, &1)
             )

      assert Enum.any?(
               events,
               &match?(%{"kind" => "store_write", "subject" => ^subject, "segmented" => true}, &1)
             )
    end
  end

  defp scenario(socket, seed, plan) do
    # The resolver orders node names. Keep the replacement so that a fresh
    # claim can race the suspended original writer after the partition heals.
    old = peer("z_server", socket)
    job = peer("j_job", socket)
    survivor = peer("a_recovery", socket)

    try do
      mesh([old, job, survivor])
      namespace = "chaos-#{seed}"
      key = {namespace, @id}
      store = Cluster.store(namespace)
      assert {:ok, owner} = call(old, Cluster, :activate, [key])
      assert node(owner) == old.node
      assert_agreement([old, job, survivor], key, owner)

      assert {:ok, %{output: "baseline"}} =
               call(old, Server, :chat, [owner, "baseline"], %{usage: :unknown})

      assert {:ok, _} = call(old, Server, :send_message, [owner, "write"])

      old_node = to_string(old.node)
      [["write", server_key, ^old_node]] = await_write(namespace)
      assert byte_size(server_key) > 0

      state = %{
        namespace: namespace,
        job_namespace: namespace <> "-job",
        old: old,
        job: job,
        survivor: survivor,
        owner: owner,
        writer: call(old, Cluster, :writer, [owner]),
        key: key,
        recovery: call(survivor, Cluster, :start_recovery, [namespace]),
        store: store,
        initial: record(store, @id),
        plan: plan
      }

      {split, [:heal | healed]} = Enum.split_while(plan.steps, &(&1 != :heal))
      state = Enum.reduce(split, state, &step/2)

      restarted = peer("j_restarted", socket)

      try do
        History.call(:heal, restarted.node, %{}, fn -> heal_and_resume(state, restarted) end)
        Enum.reduce(healed, Map.put(state, :restarted, restarted), &step/2)
      after
        stop(restarted)
      end
    after
      Enum.each([old, job, survivor], &stop/1)
    end
  end

  defp step(:start_job, %{job: job, job_namespace: namespace} = state) do
    assert :ok = call(job, Cluster, :start_oban, [false])
    {handle, id} = call(job, Cluster, :submit_job, [namespace])
    job_node = to_string(job.node)
    [["write", key, ^job_node]] = await_write(namespace)
    assert byte_size(key) > 0
    assert [[delivery, "executing", 1]] = Cluster.deliveries(id)
    store = Durable.store(handle)

    Map.merge(state, %{
      handle: handle,
      delivery: delivery,
      job_id: id,
      job_store: store,
      initial_job: record(store, id)
    })
  end

  defp step(operation, state) when operation in @faults do
    History.call(operation, node(), %{}, fn ->
      {:ok, fault(operation, state)}
    end)
    |> elem(1)
  end

  defp step(operation, state), do: Workload.step(operation, state)

  defp fault(:partition, state) do
    %{old: old, job: job, survivor: survivor, key: key, owner: owner} = state
    assert true = call(old, Node, :disconnect, [job.node])
    # Form three singleton partitions. OTP may have cut either remaining
    # link already while preventing overlapping partitions.
    call(old, :erlang, :disconnect_node, [survivor.node])
    call(job, :erlang, :disconnect_node, [survivor.node])
    for peer <- [old, job, survivor], do: assert_members([peer])

    await("the split registry forgetting the original owner", fn ->
      Enum.all?([job, survivor], &(rpc(&1, Cluster, :registered_owner, [key]) == :undefined))
    end)

    assert {:ok, replacement} = call(survivor, Cluster, :activate, [key])
    assert node(replacement) == survivor.node
    assert call(old, Cluster, :registered_owner, [key]) == owner
    assert call(job, Cluster, :registered_owner, [key]) == :undefined
    assert {:error, :continuation_pending} = call(survivor, Server, :chat, [replacement, "rival"])
    Map.put(state, :replacement, replacement)
  end

  defp fault(:pause, %{old: old, owner: owner, writer: writer} = state) do
    assert is_pid(writer)
    assert :ok = call(old, :sys, :suspend, [owner])
    assert :ok = call(old, :sys, :suspend, [writer])
    state
  end

  defp fault(:skew, state) do
    assert :ok = Cluster.skew_delivery(state.delivery, state.plan.hours)
    state
  end

  defp fault(:kill, state) do
    halt_peer(state.job)
    assert [[state.delivery, "executing", 1]] == Cluster.deliveries(state.job_id)
    state
  end

  defp fault(:recover, state) do
    assert :ok = Cluster.clock_jump()
    assert {:ok, %{applied: 1, rejected: 0}} = sweep(state)

    assert {:ok, %{status: :uncertain, effects: effects, revision: revision}} =
             Continuation.get(state.store, @id)

    assert [%{kind: :tool, effect: :write, state: :uncertain}] =
             Enum.filter(effects, &(&1.kind == :tool))

    Map.put(state, :recovered_revision, revision)
  end

  defp heal_and_resume(state, third) do
    %{old: old, survivor: survivor, key: key, store: store, replacement: replacement} = state
    %{initial: initial, namespace: namespace, job_namespace: job_namespace} = state
    healed = [old, survivor, third]
    mesh(healed)
    assert_agreement(healed, key, replacement)
    assert call(old, Process, :alive?, [state.owner])

    assert {:ok, %{applied: 1, rejected: 0}} = sweep(state)

    assert {:ok, %{status: :ready, continuation: reference, revision: ready}} =
             Continuation.get(store, @id)

    assert ready > state.recovered_revision and state.recovered_revision > initial["revision"]

    resume =
      Task.async(fn ->
        call(survivor, Cluster, :resume, [key, reference], %{usage: :unknown})
      end)

    await("replacement owner dispatching the next model request", fn ->
      if reply = Task.yield(resume, 0),
        do: flunk("resume ended before the model barrier: #{inspect(reply)}")

      Enum.any?(Cluster.observations(namespace), &match?(["finish", _, _], &1))
    end)

    current_owner = call(survivor, Cluster, :owner, [key])
    assert node(current_owner) == survivor.node
    current = record(store, @id)
    assert current["revision"] > ready
    assert current["record_id"] == initial["record_id"]
    assert current["execution"]["fence"] > initial["execution"]["fence"]
    assert {:error, :continuation_conflict} = call(third, Cluster, :resume, [key, reference])

    assert {:ok, %{lease_until: _}} = probe_authority(survivor, store, current, current)
    assert {:error, :stale_owner} = probe_authority(old, store, current, initial)

    assert :ok = call(old, :sys, :resume, [state.owner])
    assert :ok = call(old, :sys, :resume, [state.writer])
    assert :ok = call(old, Cluster, :release, [namespace, "write"])

    await("the old conversation owner terminating", fn ->
      not rpc(old, Process, :alive?, [state.owner])
    end)

    assert record(store, @id)["revision"] == current["revision"]
    assert_agreement(healed, key, current_owner)
    assert {:error, :unavailable} = call(old, Server, :send_message, [state.owner, "stale"])

    assert :ok = call(survivor, Cluster, :start_oban, [true])
    assert {[], [], nil} = call(survivor, Cluster, :rescue_jobs)
    assert [[state.delivery, "executing", 1]] == Cluster.deliveries(state.job_id)
    assert :ok = Cluster.skew_delivery(state.delivery, -state.plan.hours)
    assert {[state.delivery], [], nil} == call(survivor, Cluster, :rescue_jobs)

    assert :ok = call(survivor, Cluster, :release, [namespace, "finish"])
    assert {:ok, %{output: "finish accepted"}} = Task.await(resume, @timeout)

    await("the rescued Oban delivery completing", fn ->
      match?([[_, "completed", _]], Cluster.deliveries(state.job_id))
    end)

    assert [[delivery, "completed", attempt]] = Cluster.deliveries(state.job_id)
    assert delivery == state.delivery and attempt > 1

    assert {:ok, %{status: :succeeded, result: "job finished"}} =
             call(survivor, Durable, :status, [state.handle, state.job_id], %{usage: :unknown})

    assert_complete(store, @id, current)
    assert_complete(state.job_store, state.job_id, state.initial_job)

    old_node = to_string(old.node)
    survivor_node = to_string(survivor.node)
    job_node = to_string(state.job.node)

    assert [
             ["write", key, ^old_node],
             ["lookup", key, ^survivor_node],
             ["finish", nil, ^survivor_node]
           ] =
             Cluster.observations(namespace)

    assert [["write", key, ^job_node], ["lookup", key, ^survivor_node]] =
             Cluster.observations(job_namespace)
  end

  defp probe_authority(peer, store, current, claim) do
    command = Lease.command(claim, 90_000)
    %{"payload" => %{"owner_id" => owner, "attempt_id" => attempt, "fence" => fence}} = command

    details = %{
      subject: History.subject(store.namespace, @id),
      record_id: current["record_id"],
      revision: current["revision"],
      epoch: [owner, attempt, fence]
    }

    History.call(:authority_probe, peer.node, details, fn ->
      rpc(peer, Store, :transition, [store, :agent, @id, current["revision"], command])
    end)
  end

  defp assert_agreement(peers, key, owner) do
    await("the healed registry converging on one conversation owner", fn ->
      Enum.all?(peers, &(rpc(&1, Cluster, :owner, [key]) == owner))
    end)
  end

  defp assert_complete(store, id, last_claim) do
    record_id = last_claim["record_id"]

    assert {:ok, %{status: :completed, revision: revision, record_id: ^record_id}} =
             Continuation.get(store, id)

    assert revision > last_claim["revision"]
    trail = History.revisions(record_id)
    assert length(trail) > 3
    assert List.last(trail) == revision
  end

  defp record(store, id) do
    assert {:ok, record} = Store.load_record(store, :agent, id)
    record
  end

  defp sweep(state),
    do: call(state.survivor, Recovery, :sweep, [state.recovery, [timeout: @timeout]])

  defp await_write(namespace) do
    await("a durable tool entering its effect barrier in #{namespace}", fn ->
      case Cluster.observations(namespace) do
        [] -> false
        observations -> observations
      end
    end)
  end

  defp await(label, fun, deadline \\ System.monotonic_time(:millisecond) + @timeout) do
    case fun.() do
      false ->
        assert System.monotonic_time(:millisecond) < deadline, "timed out waiting for #{label}"
        Process.sleep(10)
        await(label, fun, deadline)

      value ->
        value
    end
  end

  defp mesh([first | rest]) do
    # Complete each merge before introducing another peer. The global protocol
    # can evict overlapping partial groups even after all links report up.
    Enum.reduce(rest, [first], fn next, peers ->
      for peer <- peers, do: assert(true = call(peer, Node, :connect, [next.node]))

      joined = peers ++ [next]
      assert_members(joined)
      for peer <- joined, do: assert(:ok = call(peer, :global, :sync))
      assert_members(joined)
      joined
    end)
  end

  defp assert_members(peers) do
    nodes = MapSet.new(peers, & &1.node)

    for peer <- peers do
      expected = MapSet.delete(nodes, peer.node)

      await("the distribution membership of #{peer.node}", fn ->
        MapSet.new(rpc(peer, Node, :list)) == expected
      end)
    end
  end

  defp peer(label, socket) do
    opts = %{
      name: :peer.random_name(String.to_charlist("exagent_chaos_" <> label)),
      host: ~c"localhost",
      connection: :standard_io,
      longnames: false,
      wait_boot: @timeout,
      args: [
        ~c"+S",
        ~c"2:2",
        ~c"-setcookie",
        ~c"exagent_chaos_fixture",
        ~c"-kernel",
        ~c"inet_dist_use_interface",
        ~c"{127,0,0,1}",
        ~c"-kernel",
        ~c"dist_auto_connect",
        ~c"never"
      ]
    }

    assert {:ok, control, node} =
             start_supervised(%{
               id: make_ref(),
               start: {:peer, :start_link, [opts]},
               restart: :temporary
             })

    peer = %{control: control, node: node}
    assert :ok = rpc(peer, :code, :add_paths, [:code.get_path()])
    assert :ok = rpc(peer, Cluster, :boot, [socket])
    peer
  end

  defp stop(peer) do
    if Process.alive?(peer.control), do: :peer.stop(peer.control)
  end
end
