defmodule ExAgent.ClusterChaosTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Jobs.Durable, Message.Usage, Server, Store}
  alias ExAgent.Continuation.{Lease, Recovery}
  alias ExAgent.Test.ClusterChaos, as: Cluster

  @moduletag :cluster_chaos
  @moduletag :capture_log
  @moduletag timeout: 300_000
  @timeout 30_000
  @id "conversation"

  setup_all do
    socket = Cluster.private_database!()
    start_supervised!({Cluster.Repo, Cluster.repo_options(socket)})
    Cluster.migrate!()
    %{socket: socket}
  end

  test "partition, kill, pause, and skew preserve C7 ownership and effect evidence", %{
    socket: socket
  } do
    seed = ExUnit.configuration()[:seed]
    rounds = System.get_env("EXAGENT_CHAOS_ROUNDS", "1") |> String.to_integer()
    assert rounds in 1..12

    for round <- 1..rounds do
      :rand.seed(:exsss, {seed + 1, round, 28})
      first_faults = Enum.shuffle([:partition, :pause, :skew])
      last_faults = Enum.shuffle([:kill, :recover])
      hours = 2 + :rand.uniform(12)
      faults = first_faults ++ last_faults

      IO.puts(
        "Cluster chaos seed=#{seed} round=#{round} faults=#{inspect(faults)} skew_hours=#{hours}"
      )

      scenario(socket, round, faults, hours)
    end
  end

  defp scenario(socket, round, faults, hours) do
    # The resolver orders node names. Keep the replacement so that a fresh
    # claim can race the suspended original writer after the partition heals.
    old = peer("z_server", socket)
    job = peer("j_job", socket)
    survivor = peer("a_recovery", socket)

    try do
      mesh([old, job, survivor])
      namespace = "chaos-conversation-#{round}"
      job_namespace = "chaos-job-#{round}"
      key = {namespace, @id}
      store = Cluster.store(namespace)
      assert {:ok, owner} = call(old, Cluster, :activate, [key])
      assert node(owner) == old.node
      assert call(survivor, Cluster, :owner, [key]) == owner
      assert {:ok, %{output: "baseline"}} = call(old, Server, :chat, [owner, "baseline"])

      assert {:ok, _} = call(old, Server, :send_message, [owner, "write"])
      assert :ok = call(job, Cluster, :start_oban, [false])
      {handle, job_id} = call(job, Cluster, :submit_job, [job_namespace])

      old_node = to_string(old.node)
      job_node = to_string(job.node)
      [["write", server_key, ^old_node]] = await_write(namespace)
      [["write", job_key, ^job_node]] = await_write(job_namespace)
      assert byte_size(server_key) > 0 and byte_size(job_key) > 0
      assert [[delivery, "executing", 1]] = Cluster.deliveries(job_id)

      initial = record(store, @id)
      job_store = Durable.store(handle)
      initial_job = record(job_store, job_id)

      state = %{
        old: old,
        job: job,
        survivor: survivor,
        owner: owner,
        writer: call(old, Cluster, :writer, [owner]),
        key: key,
        delivery: delivery,
        job_id: job_id,
        recovery: call(survivor, Cluster, :start_recovery, [namespace]),
        store: store,
        initial_job: initial_job,
        job_store: job_store,
        hours: hours
      }

      state = Enum.reduce(faults, state, &fault/2)

      restored_peer = peer("j_restarted", socket)

      try do
        heal_and_resume(state, restored_peer, initial, handle, namespace, job_namespace)
      after
        stop(restored_peer)
      end
    after
      Enum.each([old, job, survivor], &stop/1)
    end
  end

  defp fault(:partition, state) do
    %{old: old, job: job, survivor: survivor, key: key, owner: owner} = state
    assert true = call(old, Node, :disconnect, [job.node])
    # Form three singleton partitions. OTP may have cut either remaining
    # link already while preventing overlapping partitions.
    call(old, :erlang, :disconnect_node, [survivor.node])
    call(job, :erlang, :disconnect_node, [survivor.node])
    for peer <- [old, job, survivor], do: assert_members([peer])

    await("the split registry forgetting the original owner", fn ->
      Enum.all?([job, survivor], &(call(&1, Cluster, :registered_owner, [key]) == :undefined))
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
    assert :ok = Cluster.skew_delivery(state.delivery, state.hours)
    state
  end

  defp fault(:kill, state) do
    ref = Process.monitor(state.job.control)
    assert :ok = :peer.cast(state.job.control, :erlang, :halt, [137])
    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout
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

  defp heal_and_resume(state, third, initial, handle, namespace, job_namespace) do
    %{old: old, survivor: survivor, key: key, store: store, replacement: replacement} = state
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
        call(survivor, Cluster, :resume, [key, reference])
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

    assert {:error, :stale_owner} =
             call(old, Store, :transition, [
               store,
               :agent,
               @id,
               current["revision"],
               Lease.command(initial, 60_000)
             ])

    assert :ok = call(old, :sys, :resume, [state.owner])
    assert :ok = call(old, :sys, :resume, [state.writer])
    assert :ok = call(old, Cluster, :release, [namespace, "write"])

    await("the old conversation owner terminating", fn ->
      not call(old, Process, :alive?, [state.owner])
    end)

    assert record(store, @id)["revision"] == current["revision"]
    assert_agreement(healed, key, current_owner)
    assert {:error, :unavailable} = call(old, Server, :send_message, [state.owner, "stale"])

    assert :ok = call(survivor, Cluster, :start_oban, [true])
    assert {[], [], nil} = call(survivor, Cluster, :rescue_jobs)
    assert [[state.delivery, "executing", 1]] == Cluster.deliveries(state.job_id)
    assert :ok = Cluster.skew_delivery(state.delivery, -state.hours)
    assert {[state.delivery], [], nil} == call(survivor, Cluster, :rescue_jobs)

    assert :ok = call(survivor, Cluster, :release, [namespace, "finish"])
    assert {:ok, %{output: "finish accepted"} = result} = Task.await(resume, @timeout)
    assert_unknown(result)

    await("the rescued Oban delivery completing", fn ->
      match?([[_, "completed", _]], Cluster.deliveries(state.job_id))
    end)

    assert [[delivery, "completed", attempt]] = Cluster.deliveries(state.job_id)
    assert delivery == state.delivery and attempt > 1

    assert {:ok, %{status: :succeeded, result: "job finished"} = result} =
             call(survivor, Durable, :status, [handle, state.job_id])

    assert_unknown(result)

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

  defp assert_unknown(%{usage_status: :unknown, usage: usage}) do
    assert is_nil(usage) or Usage.known_measurements(usage) == %{}
    assert is_nil(usage) or is_nil(usage.input_tokens)
    assert is_nil(usage) or is_nil(usage.output_tokens)
  end

  defp assert_agreement(peers, key, owner) do
    await("the healed registry converging on one conversation owner", fn ->
      Enum.all?(peers, &(call(&1, Cluster, :owner, [key]) == owner))
    end)
  end

  defp assert_complete(store, id, last_claim) do
    record_id = last_claim["record_id"]

    assert {:ok, %{status: :completed, revision: revision, record_id: ^record_id}} =
             Continuation.get(store, id)

    assert revision > last_claim["revision"]
    trail = Cluster.revision_trail(record_id)
    assert length(trail) > 3
    assert List.last(trail) == revision
    assert Enum.sort(trail) == trail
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

  defp mesh(peers) do
    for {left, index} <- Enum.with_index(peers), right <- Enum.drop(peers, index + 1) do
      assert true = call(left, Node, :connect, [right.node])
    end

    assert_members(peers)
    for peer <- peers, do: assert(:ok = call(peer, :global, :sync))
  end

  defp assert_members(peers) do
    nodes = MapSet.new(peers, & &1.node)

    for peer <- peers do
      expected = MapSet.delete(nodes, peer.node)

      await("the distribution membership of #{peer.node}", fn ->
        MapSet.new(call(peer, Node, :list)) == expected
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
    assert :ok = call(peer, :code, :add_paths, [:code.get_path()])
    assert :ok = call(peer, Cluster, :boot, [socket])
    peer
  end

  defp stop(peer) do
    if Process.alive?(peer.control), do: :peer.stop(peer.control)
  end

  defp call(peer, module, function, args \\ []),
    do: :peer.call(peer.control, module, function, args, @timeout)
end
