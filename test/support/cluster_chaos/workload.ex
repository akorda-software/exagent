defmodule ExAgent.Test.ClusterChaos.Workload do
  @moduledoc false

  import ExUnit.Assertions
  import ExAgent.Test.ClusterChaos, only: [call: 4]

  alias ExAgent.{Continuation, Permissions, Retention, Server, Store}
  alias ExAgent.RateLimiter.Postgres, as: Quota
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.ClusterChaos, as: Cluster
  alias ExAgent.UsageLimits.Budget.Postgres, as: Ledger

  @review_id "reviewed"
  @cancel_id "cancelled"
  @timeout 5_000

  # The edges keep the barriers meaningful. Every seed exercises the same
  # entry points but chooses among all currently enabled operations.
  @operations [
    review_chat: [],
    cancel_chat: [],
    timer: [],
    reserve: [],
    start_job: [],
    pause: [],
    skew: [:start_job],
    partition: [:review_chat, :cancel_chat, :reserve, :timer],
    kill: [:partition, :pause, :skew],
    recover: [:partition, :pause, :skew],
    census_open: [:partition],
    approve: [:census_open],
    resume_approved: [:approve],
    adopt: [:resume_approved],
    census_adopted: [:adopt],
    erase: [:census_adopted],
    probe_erased: [:erase],
    cancel: [:partition],
    flow: [:partition],
    quota_partition: [:partition],
    timer_due: [:partition, :kill, :recover],
    heal: [:kill, :recover, :probe_erased, :cancel, :flow, :quota_partition, :timer_due],
    erase_flow: [:heal],
    quota_healed: [:heal],
    census_erased: [:heal],
    timer_restart: [:heal]
  ]

  def plan(seed) do
    random = :rand.seed_s(:exsss, {seed + 1, 29, 1})
    {hours, random} = :rand.uniform_s(12, random)
    {review, random} = pick([:old, :survivor], random)
    {cancel, random} = pick([:old, :survivor], random)
    {flow, random} = pick([:old, :survivor], random)

    %{
      steps: schedule(@operations, MapSet.new(), random, []),
      review_peer: review,
      cancel_peer: cancel,
      flow_peer: flow,
      hours: 2 + hours
    }
  end

  defp schedule([], _, _, steps), do: Enum.reverse(steps)

  defp schedule(remaining, done, random, steps) do
    ready =
      Enum.filter(remaining, fn {_, needs} -> Enum.all?(needs, &MapSet.member?(done, &1)) end)

    {{step, _}, random} = pick(ready, random)
    schedule(Keyword.delete(remaining, step), MapSet.put(done, step), random, [step | steps])
  end

  defp pick(choices, random) do
    {index, random} = :rand.uniform_s(length(choices), random)
    {Enum.at(choices, index - 1), random}
  end

  def step(:review_chat, state) do
    peer = state[state.plan.review_peer]
    rival = state[other(state.plan.review_peer)]
    namespace = state.namespace <> "-review"
    {owner, _run} = begin_review(peer, namespace, @review_id)

    review = %{
      peer: peer,
      rival: rival,
      owner: owner,
      namespace: namespace,
      store: Cluster.store(namespace, true)
    }

    Map.put(state, :review, review)
  end

  def step(:cancel_chat, state) do
    peer = state[state.plan.cancel_peer]
    rival = state[other(state.plan.cancel_peer)]
    namespace = state.namespace <> "-cancel"
    {owner, run} = begin_review(peer, namespace, @cancel_id)

    Map.put(state, :cancellation, %{
      peer: peer,
      rival: rival,
      owner: owner,
      run: run,
      namespace: namespace
    })
  end

  def step(:timer, state) do
    namespace = state.namespace <> "-timer"
    key = {namespace, "timer"}
    assert {:ok, owner} = call(state.job, Cluster, :activate, [key])
    assert node(owner) == state.job.node

    assert {:ok, %{status: :paused}} =
             Cluster.call(state.job, Server, :chat, [owner, "wait"], %{usage: :unknown})

    assert {:ok, [%Continuation.DeferredCall{kind: :timer}]} =
             call(state.job, Server, :pending, [owner])

    store = Cluster.store(namespace, true)
    assert {:ok, %{items: []}} = call(state.survivor, Store, :scan_recovery, [store, 10, nil])
    Map.put(state, :timer, %{namespace: namespace, store: store, key: key})
  end

  def step(:timer_due, %{timer: timer} = state) do
    sweeps =
      for peer <- [state.old, state.survivor] do
        Task.async(fn -> call(peer, Cluster, :sweep_timer, [timer.namespace]) end)
      end

    counts =
      for {:ok, %{rejected: 0, applied: applied, woken: woken}} <-
            Task.await_many(sweeps, @timeout),
          do: {applied, woken}

    # One replica commits the wake; any sweep may then deliver the same ready
    # revision (at least once, idempotent by reference).
    assert length(counts) == 2
    assert counts |> Enum.map(&elem(&1, 0)) |> Enum.sum() == 1
    assert Enum.all?(counts, fn {applied, woken} -> woken in 0..1 and woken >= applied end)

    assert {:ok, %{status: :ready, continuation: ref}} =
             call(state.survivor, Continuation, :get, [timer.store, "timer"])

    %{state | timer: Map.put(timer, :ref, ref)}
  end

  def step(:timer_restart, %{timer: timer} = state) do
    assert {:ok, %{applied: 0, rejected: 0}} =
             call(state.restarted, Cluster, :sweep_timer, [timer.namespace])

    assert {:ok, %{output: "timer resumed"}} =
             Cluster.call(state.restarted, Cluster, :resume, [timer.key, timer.ref], %{
               usage: :unknown
             })

    assert {:error, :continuation_conflict} =
             call(state.survivor, Cluster, :resume, [timer.key, timer.ref])

    initiator = to_string(state.job.node)
    assert [["timer", _, ^initiator]] = Cluster.observations(timer.namespace)
    state
  end

  def step(:census_open, %{review: review} = state) do
    assert {:ok, %{open: 1, closed: 0, unclassified: 0, groups: [%{statuses: %{pending: 1}}]}} =
             census(review)

    state
  end

  def step(:approve, %{review: review} = state) do
    assert {:ok, [request]} = call(review.peer, Server, :pending, [review.owner])

    assert {:ok, %{status: :approved, continuation: ref}} =
             call(review.rival, Continuation, :decide, [
               review.store,
               request,
               :approve,
               Cluster.authorization()
             ])

    %{state | review: Map.put(review, :ref, ref)}
  end

  def step(:resume_approved, %{review: review} = state) do
    assert {:ok, %{status: :succeeded, output: "write confirmed"}} =
             Cluster.call(review.peer, Server, :resume, [review.owner, review.ref], %{
               usage: :unknown
             })

    assert {:ok, %{status: :completed, record_id: lifetime, revision: rev}} =
             call(review.rival, Continuation, :get, [review.store, @review_id])

    assert [["write", _, peer]] = Cluster.observations(review.namespace)
    assert peer == to_string(review.peer.node)

    %{state | review: Map.merge(review, %{record_id: lifetime, revision: rev})}
  end

  def step(:adopt, %{review: review} = state) do
    args = [review.namespace, review.record_id, review.revision, "adopt"]

    assert {:ok, %{status: :completed, replayed: false, revision: revision}} =
             call(review.rival, Cluster, :adopt, args)

    assert revision > review.revision
    assert {:ok, %{replayed: true}} = call(review.peer, Cluster, :adopt, args)
    put_in(state.review.revision, revision)
  end

  def step(:census_adopted, %{review: review} = state) do
    active = Cluster.active_definition()

    assert {:ok, %{open: 0, closed: 1, unclassified: 0, groups: [%{definition: ^active}]}} =
             census(review)

    state
  end

  def step(:erase, %{review: review} = state) do
    assert {:ok, receipt} =
             call(review.peer, Retention, :erase, [
               review.store,
               @review_id,
               [owners: [review.owner]]
             ])

    assert [snapshot: :deleted, journal: :deleted, tombstone: :sealed] =
             Keyword.take(receipt, [:snapshot, :journal, :tombstone])

    state
  end

  def step(:probe_erased, %{review: review} = state) do
    snapshot = Snapshot.new(agent_id: @review_id, history: [])

    assert {:error, :subject_erased} =
             call(review.rival, Store, :save_agent_snapshot, [review.store, snapshot])

    assert {:error, :not_found} =
             call(review.rival, Cluster, :adopt, [
               review.namespace,
               review.record_id,
               review.revision,
               "adopt-after-seal"
             ])

    assert {:error, {:restore_failed, :subject_erased}} =
             call(review.rival, Cluster, :activate, [{review.namespace, @review_id}])

    state
  end

  def step(:census_erased, %{review: review} = state) do
    assert {:ok, %{open: 0, closed: 0, unclassified: 0, groups: []}} = census(review)
    state
  end

  def step(:cancel, %{cancellation: cancel} = state) do
    assert :ok = call(cancel.peer, Server, :abort_run, [cancel.owner, cancel.run])

    assert {:ok, %{status: :cancelled}} =
             call(cancel.rival, Continuation, :get, [Cluster.store(cancel.namespace), @cancel_id])

    assert [] = Cluster.observations(cancel.namespace)
    state
  end

  def step(:flow, state) do
    peer = state[state.plan.flow_peer]
    namespace = state.namespace <> "-flow"

    assert {:ok,
            %{
              status: :succeeded,
              steps: [%{id: "step", status: :succeeded, output: "write confirmed"}]
            }} =
             Cluster.call(peer, Cluster, :flow, [namespace], %{usage: :unknown})

    assert {:ok, %{status: :completed}} =
             call(peer, Continuation, :get, [Cluster.store(namespace, true), "flow"])

    assert [["write", _, writer]] = Cluster.observations(namespace)
    assert writer == to_string(peer.node)
    state
  end

  def step(:erase_flow, state) do
    namespace = state.namespace <> "-flow"
    store = Cluster.store(namespace, true)

    assert {:ok, receipt} =
             call(state.survivor, Retention, :erase, [
               store,
               "flow",
               [kind: :flow, tombstone_ttl: 60_000]
             ])

    assert receipt[:journal] == :deleted and receipt[:tombstone] == :sealed
    assert {:error, :not_found} = call(state.restarted, Continuation, :get, [store, "flow"])

    assert {:error, %ExAgent.RunError{reason: {:continuation_checkpoint_failed, :subject_erased}}} =
             call(state.restarted, Cluster, :flow, [namespace])

    assert [["write", _, _]] = Cluster.observations(namespace)
    state
  end

  def step(:reserve, state) do
    assert {:ok, budget_id} = call(state.job, Cluster, :hold_unknown_cost, [state.namespace])
    quota = Quota.new(Cluster.Repo, scope: state.namespace)
    attempt = Cluster.quota_request(state.namespace <> "-permit", 80)
    assert :ok = call(state.job, Quota, :acquire, [quota, attempt, @timeout])
    Map.merge(state, %{budget_id: budget_id, quota: quota, attempt: attempt})
  end

  def step(:quota_partition, state) do
    assert_reservations(state, state.survivor, "split", nil, false)
    state
  end

  def step(:quota_healed, state) do
    %{attempt: %{id: id, key: key}, quota: quota, restarted: peer} = state
    assert_reservations(state, peer, "replacement", nil, false)

    assert :ok =
             call(peer, Quota, :settle, [quota, key, id, {:attempted, :unknown, nil}, @timeout])

    assert_reservations(state, state.survivor, "unknown", "unknown", true)
    state
  end

  defp assert_reservations(state, peer, phase, quality, settled?) do
    %{budget_id: budget_id, namespace: namespace, quota: quota, attempt: attempt} = state
    budget = Cluster.budget_ledger(namespace)

    assert {:ok, [%{id: ^budget_id, held_cents: 0.8, request_id: "model-request"}]} =
             call(peer, Ledger, :pending, [budget])

    assert {:ok, %{limit_cents: 1, charged_cents: nil, held_cents: 0.8, partial?: true}} =
             call(peer, Ledger, :balance, [budget, @timeout])

    request = %{id: "rival-" <> phase, request_id: "rival", amount: 300_000}
    assert {:deny, :unknown} = call(peer, Ledger, :reserve, [budget, request, @timeout])

    assert [["80", nil, ^quality, ^settled?]] = call(peer, Cluster, :quota_receipt, [attempt.id])
    denied = Cluster.quota_request(namespace <> "-" <> phase, 30)
    assert {:deny, wait} = call(peer, Quota, :acquire, [quota, denied, @timeout])
    assert is_integer(wait) and wait > 0
  end

  defp begin_review(peer, namespace, id) do
    assert {:ok, owner} = call(peer, Cluster, :activate, [{namespace, id}])
    opts = [permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, run_id: run}} =
             Cluster.call(peer, Server, :chat, [owner, "review a write", opts], %{usage: :unknown})

    {owner, run}
  end

  defp census(review) do
    call(review.rival, Continuation, :census, [review.store, [page_size: 1, include_closed: true]])
  end

  defp other(:old), do: :survivor
  defp other(:survivor), do: :old
end
