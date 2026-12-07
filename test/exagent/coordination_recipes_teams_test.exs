defmodule ExAgent.CoordinationRecipesTeamsTest do
  # Recipes "Compose subteams", "Keep the team intent in a guardian actor" and
  # "Isolate tenants" (D5, G2 area 3). The first test is the offline
  # pod_nested_mutation_multitenant criterion of W7.
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, RateLimiter, Store}
  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.{CheckpointStore, Topology}
  alias ExAgent.Models.Test, as: TestModel

  defmodule Member do
    @behaviour ExAgent.Coordination.Actor
    def init(input), do: input
    def handle_signal(_, _, data), do: {data, []}
  end

  defmodule Billing do
    # A subteam returns nodes. Its head actor owns the members, so the team
    # has one actor per subteam and every name and key carries the prefix.
    def nodes(opts) do
      owner = Keyword.fetch!(opts, :owner)
      prefix = Keyword.fetch!(opts, :prefix)
      members = Keyword.fetch!(opts, :members)
      head = [name: prefix, key: {prefix, :head}, callback: Member, input: prefix, owner: owner]

      members =
        for member <- members,
            do: [
              name: :"#{prefix}_#{member}",
              key: {prefix, member},
              callback: Member,
              input: member,
              owner: prefix
            ]

      [head | members]
    end
  end

  defmodule Account do
    def nodes(members) do
      [
        [name: :account, callback: Member, input: :account],
        [name: :support, callback: Member, input: :support, owner: :account, activation: :lazy]
      ] ++ Billing.nodes(owner: :account, prefix: :billing, members: members)
    end
  end

  defmodule Guardian do
    @behaviour ExAgent.Coordination.Actor
    alias ExAgent.Coordination.Actors
    alias ExAgent.Coordination.Actors.Topology

    # Portable data only: runtime names, the team root, the desired
    # {revision, nodes} and the last revision this guardian applied.
    def init(%{runtime: %Actors{} = runtime, root: root}) do
      names = {runtime.registry, runtime.supervisor, runtime.partition}
      %{runtime: names, root: root, desired: nil, applied: nil}
    end

    def handle_signal(:apply, {revision, nodes}, data) do
      data = %{data | desired: {revision, nodes}}
      {data, [reconcile(data)]}
    end

    def handle_signal(:recovered, %{from: :checkpoint}, %{desired: {_, _}} = data),
      do: {data, [reconcile(data)]}

    def handle_signal(:job_finished, %{tag: {:reconcile, revision}}, data),
      do: {%{data | applied: revision}, []}

    def handle_signal(_type, _payload, data), do: {data, []}

    defp reconcile(%{desired: {revision, nodes}} = data) do
      {registry, supervisor, partition} = data.runtime
      runtime = %Actors{registry: registry, supervisor: supervisor, partition: partition}
      %{root: root, applied: applied} = data

      work = fn ->
        team = Topology.new!(nodes, revision: revision)

        case Topology.reconcile(runtime, root, team, expected_revision: applied) do
          # A restarted runtime has forgotten the applied revision.
          {:error, {:conflict, %{applied: nil}}} ->
            Topology.reconcile(runtime, root, team, expected_revision: nil)

          result ->
            result
        end
        |> case do
          {:ok, _report} -> {:ok, "converged"}
          {:error, _} -> {:error, "not converged"}
        end
      end

      {:job, {:reconcile, revision}, "reconcile team", work, []}
    end
  end

  def forward(_event, measurements, metadata, {pid, partitions}) do
    if metadata.partition in partitions,
      do: send(pid, {:reconciled, metadata.partition, metadata.outcome, measurements})
  end

  setup do
    unique = System.unique_integer([:positive])
    name = fn suffix -> :"#{__MODULE__}.#{suffix}.#{unique}" end
    table = name.(:table)
    start_supervised!({Store.ETS, name: table})
    jobs = start_supervised!({Jobs, name: name.(:jobs), max_running: 16})

    runtime = %Actors{
      registry: name.(:registry),
      supervisor: name.(:actors),
      jobs: jobs,
      checkpoint_store: CheckpointStore.store({Store.ETS, table})
    }

    start_supervised!({Actors, runtime})
    tenants = [{:acme, unique}, {:globex, unique}]
    id = {__MODULE__, unique}
    event = [:exagent, :actor, :topology, :reconcile]
    :ok = :telemetry.attach(id, event, &__MODULE__.forward/4, {self(), tenants})
    on_exit(fn -> :telemetry.detach(id) end)
    %{runtime: runtime, tenants: tenants, table: table}
  end

  defp activate_guardians(runtime, tenants) do
    for tenant <- tenants do
      scoped = Actors.partition(runtime, tenant)
      seed = %{runtime: scoped, root: "account"}
      {:ok, _} = Actors.get_or_start(scoped, :guardian, Guardian, seed, restart: :transient)
      scoped
    end
  end

  defp applied(scoped, revision) do
    wait_until(fn ->
      match?({:ok, %{applied: ^revision}}, Actors.call(scoped, :guardian, :peek, nil))
    end)
  end

  defp running(scoped) do
    for %{items: items} <- [Actors.list(scoped, limit: 100)], {id, _, _} <- items, do: id
  end

  test "pod_nested_mutation_multitenant: nested teams per tenant survive a runtime restart", %{
    runtime: runtime,
    tenants: [acme, globex] = tenants,
    table: table
  } do
    [a, g] = activate_guardians(runtime, tenants)

    for scoped <- [a, g],
        do:
          :ok =
            Actors.dispatch(scoped, :guardian, :apply, {1, Account.nodes([:ledger, :invoices])})

    for tenant <- tenants,
        do: assert_receive({:reconciled, ^tenant, :converged, %{started: 4}}, 5_000)

    applied(a, 1)
    applied(g, 1)

    revision_1 = [
      :guardian,
      {"account", :account},
      {"account", {:billing, :head}},
      {"account", {:billing, :invoices}},
      {"account", {:billing, :ledger}}
    ]

    # No cross activation: each partition holds only its own team.
    for scoped <- [a, g], do: assert(Enum.sort(running(scoped)) == Enum.sort(revision_1))
    refute Actors.whereis(a, {"account", :account}) == Actors.whereis(g, {"account", :account})
    assert Actors.whereis(a, {"account", :support}) == nil

    # Revision 2 adds dunning and removes invoices, live, for one tenant.
    :ok = Actors.dispatch(a, :guardian, :apply, {2, Account.nodes([:ledger, :dunning])})
    assert_receive {:reconciled, ^acme, :converged, %{started: 1, stopped: 1}}, 5_000
    applied(a, 2)

    revision_2 = revision_1 -- [{"account", {:billing, :invoices}}]
    revision_2 = [{"account", {:billing, :dunning}} | revision_2]
    assert Enum.sort(running(a)) == Enum.sort(revision_2)
    assert Enum.sort(running(g)) == Enum.sort(revision_1)

    # A stale writer is refused before any start or stop.
    before = Actors.list(a, limit: 100).items
    stale = Topology.new!(Account.nodes([:ledger, :invoices]), revision: 1)

    assert {:error, {:conflict, %{applied: 2, expected: 1}}} =
             Topology.reconcile(a, "account", stale, expected_revision: 1)

    assert Actors.list(a, limit: 100).items == before
    assert_receive {:reconciled, ^acme, :conflict, %{started: 0, stopped: 0}}

    # Restart the runtime: an orderly shutdown checkpoints both guardians,
    # and the team processes and applied revisions are gone.
    stop_supervised!(runtime.supervisor)
    assert :ets.select_count(table, [{{{:actor_checkpoint, :_}, :_, :_, :_}, [], [true]}]) == 2
    start_supervised!({Actors, runtime})
    assert running(a) == [] and running(g) == []

    [a, g] = activate_guardians(runtime, tenants)

    for tenant <- tenants,
        do: assert_receive({:reconciled, ^tenant, :conflict, _}, 5_000)

    for tenant <- tenants,
        do: assert_receive({:reconciled, ^tenant, :converged, %{stopped: 0}}, 5_000)

    applied(a, 2)
    applied(g, 1)
    assert Enum.sort(running(a)) == Enum.sort(revision_2)
    assert Enum.sort(running(g)) == Enum.sort(revision_1)
    assert Actors.whereis(globex_scope(runtime, globex), {"account", {:billing, :dunning}}) == nil
  end

  defp globex_scope(runtime, tenant), do: Actors.partition(runtime, tenant)

  test "a tenant's limiter queues its own calls without delaying another tenant", %{
    runtime: runtime
  } do
    registry = :"#{runtime.registry}.Quota"
    start_supervised!({Registry, keys: :unique, name: registry})
    gate = :atomics.new(1, [])

    for tenant <- [:acme, :globex] do
      quota = {:via, Registry, {registry, tenant}}
      limits = %{"anthropic" => [concurrency: 1]}
      start_supervised!({RateLimiter, name: quota, limits: limits}, id: {:quota, tenant})
    end

    test = self()

    agent = fn tenant, wait? ->
      call = fn _, _ ->
        if wait? do
          send(test, {:holding, tenant})
          wait_until(fn -> :atomics.get(gate, 1) == 1 end, 2_000)
        end

        "#{tenant}"
      end

      model = %TestModel{system: "anthropic", model_name: "tenant", script: [call]}
      ExAgent.new(model: model, rate_limiter: {:via, Registry, {registry, tenant}})
    end

    slow = Task.async(fn -> ExAgent.run(agent.(:acme, true), "first") end)
    # The first call holds acme's only permit before the second one asks.
    assert_receive {:holding, :acme}, 5_000
    queued = Task.async(fn -> ExAgent.run(agent.(:acme, false), "second") end)
    other = ExAgent.run(agent.(:globex, false), "other")

    assert {:ok, %{output: "globex"}} = other
    assert Task.yield(queued, 50) == nil
    :atomics.put(gate, 1, 1)
    assert {:ok, %{output: "acme"}} = Task.await(slow)
    assert {:ok, %{output: "acme"}} = Task.await(queued)
  end

  test "a host cap on actors per tenant counts its partition", %{runtime: runtime} do
    activate = fn tenant, id ->
      scoped = Actors.partition(runtime, tenant)
      # Racing activations can both pass the count: treat the cap as soft.
      if Actors.count(scoped) < 2,
        do: Actors.get_or_start(scoped, id, Member, id),
        else: {:error, :tenant_full}
    end

    assert {:ok, _} = activate.(:acme, 1)
    assert {:ok, _} = activate.(:acme, 2)
    assert {:error, :tenant_full} = activate.(:acme, 3)
    assert {:ok, _} = activate.(:globex, 1)
  end

  defp wait_until(fun, tries \\ 400) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end
end
