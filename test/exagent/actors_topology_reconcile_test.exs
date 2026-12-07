defmodule ExAgent.ActorsTopologyReconcileTest do
  use ExUnit.Case, async: true
  import Kernel, except: [node: 1]

  alias ExAgent.Coordination.Actors
  alias Actors.Topology

  defmodule Worker do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init({observer, name} = input) do
      send(observer, {:init, name, self()})
      input
    end

    @impl true
    def handle_signal(:directive, directive, data), do: {data, [directive]}

    def handle_signal(:hold, _, {observer, _} = data) do
      send(observer, {:held, self()})

      receive do
        :release -> {data, []}
      end
    end

    def handle_signal(type, info, {observer, name} = data) do
      send(observer, {name, type, info})
      {data, []}
    end
  end

  setup do
    runtime = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Supervisor}
    %{runtime: runtime}
  end

  defp node(name, opts \\ []),
    do: Keyword.merge([name: name, callback: Worker, input: {self(), name}], opts)

  defp spec(nodes, rev \\ 1), do: Topology.new!(nodes, revision: rev, max_concurrency: 2)

  test "validates the parent policy and confines transient restart to roots" do
    assert_raise ArgumentError, ~r/parent_policy/, fn ->
      spec([node(:p, parent_policy: :ignore)])
    end

    assert_raise ArgumentError, ~r/temporary for an owned node/, fn ->
      spec([node(:p), node(:c, owner: :p, opts: [restart: :transient])])
    end

    assert spec([node(:p, opts: [restart: :transient])]).nodes.p.parent_policy == :stop
  end

  test "P7 eager diamond obeys K, preserves PIDs and ensures only the lazy closure", %{
    runtime: runtime
  } do
    observer = self()

    load = fn {_, {_, key}} ->
      send(observer, {:loading, key, self()})

      receive do
        :go -> :not_found
      end
    end

    runtime = %{runtime | checkpoint_store: %{load: load}}
    start_supervised!({Actors, runtime})

    topology =
      spec([
        node(:a),
        node(:b, owner: :a),
        node(:c, depends_on: [:a]),
        node(:d, owner: :b, depends_on: [:c]),
        node(:x, activation: :lazy),
        node(:y, activation: :lazy, owner: :x),
        node(:z, activation: :lazy)
      ])

    run = Task.async(fn -> Topology.reconcile(runtime, :t, topology, expected_revision: nil) end)

    for wave <- [[:a], [:b, :c], [:d]] do
      waiting =
        for name <- wave do
          assert_receive {:loading, ^name, pid}, 1200
          pid
        end

      refute_received {:loading, _, _}
      Enum.each(waiting, &send(&1, :go))
    end

    assert {:ok, %{confirmed: [:a, :b, :c, :d], pending: [], uncertain: %{}}} = Task.await(run)
    pids = for name <- [:a, :b, :c, :d], do: Actors.whereis(runtime, {:t, name})
    assert {:ok, %{steps: []}} = Topology.reconcile(runtime, :t, topology, expected_revision: 1)
    refute_received {:loading, _, _}
    assert pids == for(name <- [:a, :b, :c, :d], do: Actors.whereis(runtime, {:t, name}))
    lazy = Task.async(fn -> Topology.ensure_node(runtime, :t, topology, :y) end)

    for name <- [:x, :y] do
      assert_receive {:loading, ^name, pid}, 1200
      send(pid, :go)
    end

    assert {:ok, %{confirmed: [:x, :y]}} = Task.await(lazy)
    assert %{d: :running, y: :running, z: :absent} = Topology.status(runtime, :t, topology)
  end

  test "P8 a foreign child and its dependents remain intact", %{runtime: rt} do
    start_supervised!({Actors, rt})
    {:ok, foreign} = Actors.start(rt, :foreign, Worker, {self(), :foreign})

    {:ok, _} =
      Actors.call(
        rt,
        :foreign,
        :directive,
        {:spawn, :owned, {:t, :child}, Worker, {self(), :stray}, :stop, :temporary}
      )

    child = Actors.whereis(rt, {:t, :child})
    topology = spec([node(:child), node(:next, depends_on: [:child]), node(:independent)])
    assert {:error, report} = Topology.reconcile(rt, :t, topology)
    assert report.conflicts == %{child: %{expected: :root, observed: {:foreign, :owned}}}
    assert report.confirmed == [:independent]
    assert report.pending == [:child, :next]
    assert {:ok, %{parent: %{pid: ^foreign}}} = Actors.snapshot(rt, {:t, :child})
    assert child == Actors.whereis(rt, {:t, :child})
    refute Actors.whereis(rt, {:t, :next})
  end

  test "P8 concurrent and stale writers have zero effects, revisions are scoped", %{runtime: rt} do
    observer = self()

    rt = %{
      rt
      | checkpoint_store: %{
          load: fn
            {_, {:team, :winner}} ->
              send(observer, {:waiting, self()})

              receive do
                :go -> :not_found
              end

            _ ->
              :not_found
          end
        }
    }

    start_supervised!({Actors, rt})
    v1 = spec([node(:first)])
    assert {:ok, _} = Topology.reconcile(rt, :team, v1)
    # B2/F08: an applied empty topology forgets the team, so the starting
    # revision 1 now comes from a one-node intent instead of spec([]).
    won = spec([node(:first), node(:winner)], 2)
    lost = spec([node(:first), node(:loser)], 3)
    run = Task.async(fn -> Topology.reconcile(rt, :team, won, expected_revision: 1) end)
    assert_receive {:waiting, pid}

    assert {:error, {:conflict, %{reason: :in_progress}}} =
             Topology.reconcile(rt, :team, lost, expected_revision: 1)

    send(pid, :go)
    assert {:ok, _} = Task.await(run)

    assert {:error, {:conflict, %{reason: :stale_revision, applied: 2}}} =
             Topology.reconcile(rt, :team, lost, expected_revision: 1)

    refute Actors.whereis(rt, {:team, :loser})

    assert {:ok, _} =
             Topology.reconcile(Actors.partition(rt, :other), :team, lost, expected_revision: nil)

    assert {:ok, _} = Topology.reconcile(rt, :other, lost, expected_revision: nil)
  end

  test "reverse removal and real parent callbacks, stop_child and orphan policy", %{runtime: rt} do
    start_supervised!({Actors, rt})
    v1 = spec([node(:p), node(:c, owner: :p), node(:leaf, owner: :c)])
    assert {:ok, _} = Topology.reconcile(rt, :t, v1)

    assert {:ok, %{resources: %{{:child, {:topology, :c}} => %{pid: child}}}} =
             Actors.snapshot(rt, {:t, :p})

    assert child == Actors.whereis(rt, {:t, :c})

    assert {:ok, %{steps: [stop: :leaf, stop: :c, stop: :p]}} =
             Topology.reconcile(rt, :t, spec([], 2), previous: v1)

    assert Enum.all?([:leaf, :c, :p], &(Actors.whereis(rt, {:t, &1}) == nil))

    t = spec([node(:p), node(:c, owner: :p, parent_policy: :emit_orphan)])
    assert {:ok, _} = Topology.reconcile(rt, :second, t)
    pid = Actors.whereis(rt, {:second, :c})
    Process.exit(pid, :kill)
    assert_receive {:p, :resource_exited, %{tag: {:topology, :c}, pid: ^pid, reason: :killed}}
    assert {:ok, _} = Topology.reconcile(rt, :second, t)
    assert {:ok, _} = Actors.call(rt, {:second, :p}, :directive, {:stop_child, {:topology, :c}})
    assert Actors.whereis(rt, {:second, :c}) == nil
    assert {:ok, _} = Topology.reconcile(rt, :second, t)
    parent = Actors.whereis(rt, {:second, :p})
    Process.exit(parent, :kill)
    assert_receive {:c, :orphaned, %{parent: {:second, :p}, reason: :killed}}
    assert Process.alive?(Actors.whereis(rt, {:second, :c}))
  end

  test "P9 an uncertain stop fences replacements until its specific PID exits", %{runtime: rt} do
    start_supervised!({Actors, rt})
    old = spec([node(:item), node(:child, owner: :item)])
    new = spec([node(:item, key: :replacement), node(:follower, depends_on: [:item])], 2)
    assert {:ok, _} = Topology.reconcile(rt, :t, old)
    pid = Actors.whereis(rt, {:t, :item})
    mon = Process.monitor(pid)
    held = Task.async(fn -> Actors.dispatch(rt, {:t, :item}, :hold, nil) end)
    assert_receive {:held, ^pid}

    assert {:error, report} =
             Topology.reconcile(rt, :t, new, previous: old, expected_revision: 1, timeout: 100)

    assert report.confirmed == [:child]
    assert report.pending == [:follower]
    assert %{item: {:stop, _}} = report.uncertain
    assert report.applied_revision == 1
    assert %{item: {:uncertain, {:stop, _}}} = Topology.status(rt, :t, new)

    assert {:error, %{steps: [], uncertain: %{item: _}}} =
             Topology.reconcile(rt, :t, new, expected_revision: 1)

    assert Actors.whereis(rt, {:t, :replacement}) == nil
    send(pid, :release)
    assert :ok == Task.await(held)
    assert_receive {:DOWN, ^mon, :process, ^pid, _}

    assert {:ok, %{applied_revision: 2, confirmed: [:child, :follower, :item]}} =
             Topology.reconcile(rt, :t, new, expected_revision: 1)

    assert %{follower: :running, item: :running} = Topology.status(rt, :t, new)
  end

  test "a caller lost in a cold load leaves a monitored lease and an observable receipt", %{
    runtime: rt
  } do
    observer = self()

    rt = %{
      rt
      | checkpoint_store: %{
          load: fn _ ->
            send(observer, {:loading, self()})

            receive do
              :go -> :not_found
            end
          end
        }
    }

    start_supervised!({Actors, rt})
    t = spec([node(:cold)])
    {caller, mon} = spawn_monitor(fn -> Topology.reconcile(rt, :t, t) end)
    assert_receive {:loading, loader}
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^mon, :process, ^caller, _}
    assert %{cold: {:uncertain, {:start, _}}} = Topology.status(rt, :t, t)
    assert {:error, %{uncertain: %{cold: _}, steps: []}} = Topology.reconcile(rt, :t, t)
    refute_received {:loading, _}
    send(loader, :go)
    assert_receive {:cold, :started, nil}
    assert {:ok, %{confirmed: [:cold], steps: [start: :cold]}} = Topology.reconcile(rt, :t, t)
  end

  test "a failed replacement wave keeps confirmed siblings and retries only missing nodes", %{
    runtime: rt
  } do
    gate = :ets.new(:load_gate, [:public])
    :ets.insert(gate, {:bad, true})

    rt = %{
      rt
      | checkpoint_store: %{
          load: fn
            {_, {:t, :new_b}} ->
              if :ets.member(gate, :bad), do: {:error, :store_down}, else: :not_found

            _ ->
              :not_found
          end
        }
    }

    start_supervised!({Actors, rt})
    old = spec([node(:a), node(:b)])

    next =
      spec(
        [
          node(:a, input: {self(), :new_a}),
          node(:b, key: :new_b),
          node(:z, depends_on: [:a, :b])
        ],
        2
      )

    assert {:ok, _} = Topology.reconcile(rt, :t, old)
    original = Actors.whereis(rt, {:t, :a})

    assert {:error, %{confirmed: [:a], pending: [:b, :z], failures: %{b: :store_down}}} =
             Topology.reconcile(rt, :t, next)

    replacement = Actors.whereis(rt, {:t, :a})
    assert replacement != original
    refute Process.alive?(original)
    assert {:error, {:conflict, _}} = Topology.ensure_node(rt, :t, next, :a)
    :ets.delete(gate, :bad)
    assert {:ok, %{steps: [start: :b, start: :z]}} = Topology.reconcile(rt, :t, next)
    assert replacement == Actors.whereis(rt, {:t, :a})
  end

  test "topology adoption honours the owner's max_resources budget", %{runtime: rt} do
    rt = %{rt | max_resources: 1}
    start_supervised!({Actors, rt})
    topology = spec([node(:p), node(:c1, owner: :p), node(:c2, owner: :p)])

    assert {:error, %{failures: failures}} = Topology.reconcile(rt, :t, topology)
    assert [{_, {:capacity, :resources, 2}}] = Map.to_list(failures)
    assert %{p: :running} = status = Topology.status(rt, :t, topology)
    assert Enum.count([:c1, :c2], &(status[&1] == :running)) == 1
  end
end
