defmodule ExAgent.Coordination.Actors.TopologyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.Coordination.Actors.Topology

  defmodule WorkerA do
  end

  defmodule WorkerB do
  end

  defp node_def(name, overrides \\ []) do
    Keyword.merge([name: name, callback: WorkerA], overrides)
  end

  defp wave_index_map(waves) do
    waves
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {wave, idx}, acc ->
      Enum.reduce(wave, acc, fn name, inner -> Map.put(inner, name, idx) end)
    end)
  end

  describe "construction and option validation (boundary ArgumentError)" do
    test "builds an empty topology with bounded defaults" do
      assert {:ok, %Topology{} = topology} = Topology.new([])
      assert topology.revision == 1
      assert topology.max_nodes == 64
      assert topology.max_edges == 256
      assert topology.max_depth == 16
      assert topology.max_concurrency == 8
      assert Topology.size(topology) == 0
      assert Topology.nodes(topology) == []
      assert Topology.roots(topology) == []
    end

    test "supports map and keyword node definitions, string names, opaque revisions, and verbatim lifecycle opts" do
      lifecycle = [restart: :transient, idle_timeout: 30_000, max_restarts: 5, max_seconds: 10]

      {:ok, topology} =
        Topology.new(
          [
            %{
              name: :coordinator,
              key: {:team, :coord},
              callback: WorkerA,
              input: %{role: :lead},
              opts: lifecycle
            },
            [
              name: "worker_1",
              callback: WorkerB,
              owner: :coordinator,
              depends_on: [:coordinator, :coordinator],
              activation: :lazy,
              opts: [restart: :temporary, idle_timeout: :infinity, max_restarts: 0]
            ]
          ],
          revision: "rev-2026-12-05",
          max_nodes: 10,
          max_edges: 20,
          max_depth: 5,
          max_concurrency: 2
        )

      assert topology.revision == "rev-2026-12-05"
      assert Topology.size(topology) == 2
      assert Topology.roots(topology) == [:coordinator]
      assert Topology.owned_children(topology, :coordinator) == ["worker_1"]
      assert Topology.dependencies_of(topology, "worker_1") == [:coordinator]
      assert Topology.dependencies_of(topology, :missing) == []

      assert {:ok, coord} = Topology.fetch_node(topology, :coordinator)
      assert coord.key == {:team, :coord}
      assert coord.callback == WorkerA
      assert coord.input == %{role: :lead}
      assert coord.owner == :root
      assert coord.depends_on == []
      assert coord.activation == :eager
      assert coord.opts == lifecycle

      assert {:ok, worker} = Topology.fetch_node(topology, "worker_1")
      assert worker.key == "worker_1"
      assert worker.depends_on == [:coordinator]
      assert worker.activation == :lazy
      assert :error == Topology.fetch_node(topology, :missing)
    end

    test "rejects invalid team options and malformed node specs with ArgumentError" do
      assert_raise ArgumentError, ~r/topology nodes must be a list/, fn ->
        apply(Topology, :new, [%{a: %{callback: WorkerA}}])
      end

      assert_raise ArgumentError, ~r/unknown or duplicate topology options/, fn ->
        Topology.new([], bogus: 1)
      end

      assert_raise ArgumentError, ~r/invalid topology option :revision/, fn ->
        Topology.new([], revision: "")
      end

      assert_raise ArgumentError, ~r/invalid topology option :revision/, fn ->
        Topology.new([], revision: :v1)
      end

      assert_raise ArgumentError, ~r/invalid topology option :max_nodes/, fn ->
        Topology.new([], max_nodes: 0)
      end

      assert_raise ArgumentError, ~r/invalid topology option :max_edges/, fn ->
        Topology.new([], max_edges: -1)
      end

      assert_raise ArgumentError, ~r/invalid topology option :max_depth/, fn ->
        Topology.new([], max_depth: 0)
      end

      assert_raise ArgumentError, ~r/invalid topology option :max_concurrency/, fn ->
        Topology.new([], max_concurrency: 0)
      end

      assert_raise ArgumentError, ~r/must be a map or keyword list/, fn ->
        Topology.new([:not_a_node])
      end

      assert_raise ArgumentError, ~r/missing required topology node options/, fn ->
        Topology.new([%{name: :a}])
      end

      assert_raise ArgumentError, ~r/unknown or duplicate topology node options/, fn ->
        Topology.new([%{name: :a, callback: WorkerA, extra: true}])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :name/, fn ->
        Topology.new([node_def(:root)])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :name/, fn ->
        Topology.new([node_def("")])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :key/, fn ->
        Topology.new([node_def(:a, key: nil)])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :callback/, fn ->
        Topology.new([%{name: :a, callback: "not_a_module"}])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :owner/, fn ->
        Topology.new([node_def(:a, owner: 123)])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :depends_on/, fn ->
        Topology.new([node_def(:a, depends_on: :b)])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :depends_on/, fn ->
        Topology.new([node_def(:a, depends_on: [:root])])
      end

      assert_raise ArgumentError, ~r/invalid topology node option :activation/, fn ->
        Topology.new([node_def(:a, activation: :on_demand)])
      end
    end

    test "validates lifecycle opts shape matching C-3 get_or_start/5 and rejects :attach" do
      assert_raise ArgumentError,
                   ~r/topology node lifecycle options must be a keyword list/,
                   fn ->
                     Topology.new([node_def(:a, opts: %{restart: :transient})])
                   end

      assert_raise ArgumentError, ~r/unknown or duplicate topology node lifecycle options/, fn ->
        Topology.new([node_def(:a, opts: [attach: self()])])
      end

      assert_raise ArgumentError, ~r/invalid topology node lifecycle option :restart/, fn ->
        Topology.new([node_def(:a, opts: [restart: :permanent])])
      end

      assert_raise ArgumentError, ~r/invalid topology node lifecycle option :idle_timeout/, fn ->
        Topology.new([node_def(:a, opts: [idle_timeout: 0])])
      end

      assert_raise ArgumentError, ~r/invalid topology node lifecycle option :max_restarts/, fn ->
        Topology.new([node_def(:a, opts: [max_restarts: -1])])
      end

      assert_raise ArgumentError, ~r/invalid topology node lifecycle option :max_seconds/, fn ->
        Topology.new([node_def(:a, opts: [max_seconds: 0])])
      end
    end

    test "new!/2 returns struct on valid graph and raises ArgumentError naming culprit node on invalid graph" do
      topology = Topology.new!([node_def(:a)])
      assert %Topology{} = topology

      assert_raise ArgumentError, ~r/cycle.*:a/i, fn ->
        Topology.new!([node_def(:a, owner: :a)])
      end
    end
  end

  describe "criterion 1: diamond with independent lazy node and minimal plan_ensure" do
    test "plans diamond waves in strict prerequisite order and excludes independent lazy node" do
      topology =
        Topology.new!([
          node_def(:indexer, owner: :root),
          node_def(:enricher, owner: :indexer),
          node_def(:scorer, owner: :root, depends_on: [:indexer]),
          node_def(:analyst, owner: :enricher, depends_on: [:scorer]),
          node_def(:inspector, owner: :root, activation: :lazy)
        ])

      plan = Topology.plan(topology)

      assert plan.revision == 1
      assert plan.previous_revision == nil
      assert plan.stop_waves == []
      assert plan.conflicts == %{}
      assert plan.blocked == %{}
      assert plan.empty? == false

      assert plan.start_waves == [
               [:indexer],
               [:enricher, :scorer],
               [:analyst]
             ]

      refute :inspector in List.flatten(plan.start_waves)

      # plan_ensure on independent lazy node activates only :inspector
      assert {:ok, ensure_plan} = Topology.plan_ensure(topology, :inspector, %{})
      assert ensure_plan.start_waves == [[:inspector]]
      assert ensure_plan.stop_waves == []
      assert ensure_plan.empty? == false
    end

    test "plan_ensure for a lazy node with prerequisites includes only absent prerequisites" do
      topology =
        Topology.new!([
          node_def(:indexer, owner: :root),
          node_def(:enricher, owner: :indexer),
          node_def(:cache, owner: :root, activation: :lazy, depends_on: [:indexer]),
          node_def(:inspector, owner: :enricher, depends_on: [:cache], activation: :lazy),
          node_def(:unrelated, owner: :root)
        ])

      # :indexer is already running; :enricher, :cache, and :inspector are absent; :unrelated is ignored
      observed = %{indexer: :running, enricher: :absent, cache: :absent, inspector: :absent}

      assert {:ok, ensure_plan} = Topology.plan_ensure(topology, :inspector, observed)
      assert ensure_plan.start_waves == [[:cache, :enricher], [:inspector]]
      assert ensure_plan.stop_waves == []
      assert ensure_plan.conflicts == %{}
      assert ensure_plan.blocked == %{}
      assert ensure_plan.empty? == false
      refute :indexer in List.flatten(ensure_plan.start_waves)
      refute :unrelated in List.flatten(ensure_plan.start_waves)

      # When all prerequisites and target are running, plan_ensure is empty
      all_running = %{
        indexer: :running,
        enricher: :running,
        cache: :running,
        inspector: :running
      }

      assert {:ok, empty_ensure} = Topology.plan_ensure(topology, :inspector, all_running)
      assert empty_ensure.start_waves == []
      assert empty_ensure.empty? == true

      # Unknown node returns structured error
      assert {:error, {:unknown_node, %{node: :ghost}}} =
               Topology.plan_ensure(topology, :ghost, %{})
    end

    test "preserves transitive ordering even when an intermediate node is already running" do
      topology =
        Topology.new!([
          node_def(:a, owner: :root),
          node_def(:b, owner: :a),
          node_def(:c, owner: :b)
        ])

      plan = Topology.plan(topology, %{a: :absent, b: :running, c: :absent})
      assert plan.start_waves == [[:a], [:c]]
    end
  end

  describe "criterion 2: cycles, unknown references, eager->lazy, duplicates, and limits with culprit node" do
    test "rejects duplicate node names and duplicate actor keys" do
      assert {:error, {:duplicate_name, %{node: :a}}} =
               Topology.new([node_def(:a), node_def(:a, key: :other)])

      assert {:error, {:duplicate_key, %{node: :b, existing_node: :a, key: :shared}}} =
               Topology.new([node_def(:a, key: :shared), node_def(:b, key: :shared)])
    end

    test "rejects unknown owner and unknown dependency with offending node" do
      assert {:error, {:unknown_owner, %{node: :child, owner: :missing_owner}}} =
               Topology.new([node_def(:child, owner: :missing_owner)])

      assert {:error, {:unknown_dependency, %{node: :worker, dependency: :missing_dep}}} =
               Topology.new([
                 node_def(:root_node),
                 node_def(:worker, depends_on: [:root_node, :missing_dep])
               ])
    end

    test "rejects self cycles, owner cycles, dependency cycles, and mixed owner+dependency cycles" do
      # Self owner
      assert {:error, {:cycle, %{node: :self_o, path: [:self_o, :self_o]}}} =
               Topology.new([node_def(:self_o, owner: :self_o)])

      # Self dependency
      assert {:error, {:cycle, %{node: :self_d, path: [:self_d, :self_d]}}} =
               Topology.new([node_def(:self_d, depends_on: [:self_d])])

      # Pure owner cycle
      assert {:error, {:cycle, %{node: culprit, path: path}}} =
               Topology.new([
                 node_def(:a, owner: :b),
                 node_def(:b, owner: :a)
               ])

      assert culprit in [:a, :b]
      assert hd(path) == culprit and List.last(path) == culprit
      assert length(path) == 3

      # Pure depends_on cycle
      assert {:error, {:cycle, %{node: culprit, path: path}}} =
               Topology.new([
                 node_def(:a, depends_on: [:c]),
                 node_def(:b, depends_on: [:a]),
                 node_def(:c, depends_on: [:b])
               ])

      assert culprit in [:a, :b, :c]
      assert hd(path) == culprit and List.last(path) == culprit
      assert Enum.sort(Enum.uniq(path)) == [:a, :b, :c]

      # Mixed owner + depends_on cycle: :a owns :b, :b owns :c, :a depends_on [:c]
      assert {:error, {:cycle, %{node: culprit, path: path}}} =
               Topology.new([
                 node_def(:a, owner: :root, depends_on: [:c]),
                 node_def(:b, owner: :a),
                 node_def(:c, owner: :b)
               ])

      assert culprit == :a
      assert path == [:a, :b, :c, :a]
    end

    test "rejects eager nodes owned by or depending on lazy nodes" do
      assert {:error,
              {:eager_depends_on_lazy,
               %{node: :child, dependency: :lazy_parent, relation: :owner}}} =
               Topology.new([
                 node_def(:lazy_parent, activation: :lazy),
                 node_def(:child, owner: :lazy_parent, activation: :eager)
               ])

      assert {:error,
              {:eager_depends_on_lazy,
               %{node: :analyst, dependency: :lazy_cache, relation: :depends_on}}} =
               Topology.new([
                 node_def(:lazy_cache, activation: :lazy),
                 node_def(:analyst, depends_on: [:lazy_cache], activation: :eager)
               ])

      # Lazy depending on eager or lazy is allowed
      assert {:ok, _} =
               Topology.new([
                 node_def(:base, activation: :eager),
                 node_def(:lazy_mid, owner: :base, activation: :lazy),
                 node_def(:lazy_leaf, owner: :lazy_mid, depends_on: [:base], activation: :lazy)
               ])
    end

    test "rejects excesses of max_nodes, max_edges, and max_depth with culprit node" do
      # max_nodes
      assert {:error, {:max_nodes_exceeded, %{node: :c, count: 3, limit: 2}}} =
               Topology.new([node_def(:a), node_def(:b), node_def(:c)], max_nodes: 2)

      # max_edges (0 allowed)
      assert {:error, {:max_edges_exceeded, %{node: :b, count: 1, limit: 0}}} =
               Topology.new([node_def(:a), node_def(:b, owner: :a)], max_edges: 0)

      # max_edges (combined owner + depends_on)
      assert {:error, {:max_edges_exceeded, %{node: :c, count: 3, limit: 2}}} =
               Topology.new(
                 [
                   node_def(:a),
                   node_def(:b, owner: :a),
                   node_def(:c, owner: :a, depends_on: [:b])
                 ],
                 max_edges: 2
               )

      # Deduplicated owner + depends_on to same target counts as 1 edge
      assert {:ok, _} =
               Topology.new(
                 [node_def(:a), node_def(:b, owner: :a, depends_on: [:a])],
                 max_edges: 1
               )

      # max_depth
      assert {:error, {:max_depth_exceeded, %{node: :c, depth: 3, limit: 2}}} =
               Topology.new(
                 [
                   node_def(:a),
                   node_def(:b, owner: :a),
                   node_def(:c, depends_on: [:b])
                 ],
                 max_depth: 2
               )
    end
  end

  describe "criterion 3: idempotence and owner_conflict isolation" do
    test "calling plan twice with all nodes running yields identical empty plans" do
      topology =
        Topology.new!([
          node_def(:a),
          node_def(:b, owner: :a),
          node_def(:c, depends_on: [:a]),
          node_def(:lazy_z, depends_on: [:b], activation: :lazy)
        ])

      observed = %{a: :running, b: :running, c: :running, lazy_z: :absent}

      plan1 = Topology.plan(topology, observed)
      plan2 = Topology.plan(topology, observed)

      assert plan1 == plan2
      assert plan1.start_waves == []
      assert plan1.stop_waves == []
      assert plan1.conflicts == %{}
      assert plan1.blocked == %{}
      assert plan1.empty? == true
    end

    test "leaves owner_conflict nodes intact, reports them, and does not plan their dependents" do
      topology =
        Topology.new!([
          node_def(:a),
          node_def(:b, owner: :a),
          node_def(:c, owner: :b),
          node_def(:d, depends_on: [:c]),
          node_def(:e, depends_on: [:a]),
          node_def(:lazy_on_b, depends_on: [:b], activation: :lazy),
          node_def(:lazy_clean, depends_on: [:e], activation: :lazy)
        ])

      conflict_info = %{expected_owner: :a, actual_owner: :foreign_root}

      observed = %{
        a: :running,
        b: {:owner_conflict, conflict_info},
        c: :absent,
        d: :absent,
        e: :absent,
        foreign_removed: {:owner_conflict, %{actual_owner: :other}}
      }

      plan = Topology.plan(topology, observed)

      assert plan.conflicts == %{
               b: conflict_info,
               foreign_removed: %{actual_owner: :other}
             }

      assert plan.blocked == %{c: [:b], d: [:b]}
      assert plan.start_waves == [[:e]]
      assert plan.stop_waves == []
      assert plan.empty? == false

      # Calling plan_ensure on conflicted node or dependent does not schedule anything
      assert {:ok, ensure_b} = Topology.plan_ensure(topology, :b, observed)
      assert ensure_b.start_waves == []
      assert ensure_b.conflicts == %{b: conflict_info}
      assert ensure_b.blocked == %{}
      assert ensure_b.empty? == true

      assert {:ok, ensure_lazy_b} = Topology.plan_ensure(topology, :lazy_on_b, observed)
      assert ensure_lazy_b.start_waves == []
      assert ensure_lazy_b.conflicts == %{b: conflict_info}
      assert ensure_lazy_b.blocked == %{lazy_on_b: [:b]}
      assert ensure_lazy_b.empty? == true

      # Unrelated lazy node is NOT blocked by conflict outside its prerequisite closure
      assert {:ok, ensure_clean} = Topology.plan_ensure(topology, :lazy_clean, observed)
      assert ensure_clean.start_waves == [[:e], [:lazy_clean]]
      assert ensure_clean.conflicts == %{}
      assert ensure_clean.blocked == %{}
    end

    test "plan_ensure fails closed when target has both a conflicted and an absent sibling prerequisite" do
      topology =
        Topology.new!([
          node_def(:good_dep),
          node_def(:bad_dep),
          node_def(:target, depends_on: [:good_dep, :bad_dep], activation: :lazy)
        ])

      observed = %{
        good_dep: :absent,
        bad_dep: {:owner_conflict, %{owner: :stranger}},
        target: :absent
      }

      assert {:ok, ensure_plan} = Topology.plan_ensure(topology, :target, observed)
      assert ensure_plan.start_waves == []
      assert ensure_plan.conflicts == %{bad_dep: %{owner: :stranger}}
      assert ensure_plan.blocked == %{target: [:bad_dep]}
      assert ensure_plan.empty? == true
    end

    test "rejects malformed observed states and plan options with ArgumentError" do
      topology = Topology.new!([node_def(:a)])

      assert_raise ArgumentError, ~r/observed state must be a map/, fn ->
        Topology.plan(topology, [:a])
      end

      assert_raise ArgumentError, ~r/invalid observed state/, fn ->
        Topology.plan(topology, %{a: :crashed})
      end

      assert_raise ArgumentError, ~r/invalid observed topology node name/, fn ->
        Topology.plan(topology, %{root: :running})
      end

      assert_raise ArgumentError, ~r/invalid topology plan option :previous/, fn ->
        Topology.plan(topology, %{}, previous: :not_a_topology)
      end

      assert_raise ArgumentError, ~r/invalid topology node name/, fn ->
        apply(Topology, :plan_ensure, [topology, :root, %{}])
      end
    end
  end

  describe "criterion 4: revision change removing node with descendants in reverse order" do
    test "stops removed subtree in reverse order from descendants to root while preserving surviving nodes" do
      v1 =
        Topology.new!(
          [
            node_def(:keep),
            node_def(:team_root),
            node_def(:mid_a, owner: :team_root),
            node_def(:mid_b, owner: :team_root),
            node_def(:leaf, owner: :mid_a, depends_on: [:mid_b])
          ],
          revision: 1
        )

      v2 = Topology.new!([node_def(:keep)], revision: 2)

      observed = %{
        keep: :running,
        team_root: :running,
        mid_a: :running,
        mid_b: :running,
        leaf: :running
      }

      plan = Topology.plan(v2, observed, previous: v1)

      assert plan.revision == 2
      assert plan.previous_revision == 1
      assert plan.start_waves == []
      assert plan.conflicts == %{}
      assert plan.blocked == %{}
      assert plan.empty? == false

      assert plan.stop_waves == [
               [:leaf],
               [:mid_a, :mid_b],
               [:team_root]
             ]
    end

    test "preserves reverse ancestor order when intermediate removed node is already absent and honors max_concurrency" do
      v1 =
        Topology.new!(
          [
            node_def(:root_a),
            node_def(:mid_b, owner: :root_a),
            node_def(:leaf_c, owner: :mid_b),
            node_def(:leaf_d, owner: :mid_b)
          ],
          revision: 1
        )

      v2 = Topology.new!([], revision: 2, max_concurrency: 1)

      observed = %{root_a: :running, mid_b: :absent, leaf_c: :running, leaf_d: :running}
      plan = Topology.plan(v2, observed, previous: v1)

      assert plan.stop_waves == [[:leaf_c], [:leaf_d], [:root_a]]
    end

    test "stops unknown running nodes even without :previous" do
      v2 = Topology.new!([node_def(:keep)], revision: 2, max_concurrency: 2)
      observed = %{keep: :running, old_a: :running, old_b: :running, old_c: :running}

      plan = Topology.plan(v2, observed)
      assert plan.start_waves == []
      assert plan.stop_waves == [[:old_a, :old_b], [:old_c]]
    end

    test "on revision change with modified node spec, tears down owned subtree in reverse and restarts in forward order" do
      v1 =
        Topology.new!(
          [
            node_def(:root_a, callback: WorkerA),
            node_def(:child_b, owner: :root_a),
            node_def(:grand_c, owner: :child_b),
            node_def(:independent_dep, depends_on: [:root_a])
          ],
          revision: 1
        )

      v2 =
        Topology.new!(
          [
            node_def(:root_a, callback: WorkerB),
            node_def(:child_b, owner: :root_a),
            node_def(:grand_c, owner: :child_b),
            node_def(:independent_dep, depends_on: [:root_a])
          ],
          revision: 2
        )

      observed = %{
        root_a: :running,
        child_b: :running,
        grand_c: :running,
        independent_dep: :running
      }

      plan = Topology.plan(v2, observed, previous: v1)

      # :independent_dep only depends_on :root_a (not owned), so it is not torn down
      assert plan.stop_waves == [[:grand_c], [:child_b], [:root_a]]
      assert plan.start_waves == [[:root_a], [:child_b], [:grand_c]]

      # With same revision, no replacement occurs
      same_rev_v2 = %{v2 | revision: 1}
      no_replace_plan = Topology.plan(same_rev_v2, observed, previous: v1)
      assert no_replace_plan.empty? == true
    end
  end

  describe "StreamData properties" do
    defp dag_generator do
      gen all(
            node_count <- integer(1..18),
            max_concurrency <- integer(1..6),
            specs <- dag_nodes_generator(node_count)
          ) do
        {specs, max_concurrency}
      end
    end

    defp dag_nodes_generator(node_count) do
      # Generate nodes in topological order n_0 .. n_{k-1} so edges only point
      # to strictly earlier indices (guaranteed acyclic) and eager nodes never
      # reference lazy nodes.
      gen all(
            activations <- list_of(member_of([:eager, :lazy]), length: node_count),
            edge_choices <-
              fixed_list(
                for idx <- 0..(node_count - 1) do
                  if idx == 0 do
                    constant({:root, []})
                  else
                    gen all(
                          owner_idx <- one_of([constant(:root), integer(0..(idx - 1))]),
                          dep_indices <- list_of(integer(0..(idx - 1)), max_length: 3)
                        ) do
                      {owner_idx, Enum.uniq(dep_indices)}
                    end
                  end
                end
              )
          ) do
        names = Enum.map(0..(node_count - 1), &:"n_#{&1}")

        # Promote any prerequisite of an eager node to eager so the generated
        # DAG is valid under our eager->lazy rejection rule.
        resolved_activations =
          Enum.reduce((node_count - 1)..0//-1, List.to_tuple(activations), fn idx, act_tuple ->
            if elem(act_tuple, idx) == :eager do
              {owner_idx, dep_indices} = Enum.at(edge_choices, idx)

              prereq_indices =
                case owner_idx do
                  :root -> dep_indices
                  i -> [i | dep_indices]
                end

              Enum.reduce(prereq_indices, act_tuple, fn p_idx, acc ->
                put_elem(acc, p_idx, :eager)
              end)
            else
              act_tuple
            end
          end)

        for idx <- 0..(node_count - 1) do
          name = Enum.at(names, idx)
          {owner_idx, dep_indices} = Enum.at(edge_choices, idx)
          owner = if owner_idx == :root, do: :root, else: Enum.at(names, owner_idx)
          deps = Enum.map(dep_indices, &Enum.at(names, &1))

          %{
            name: name,
            key: {:actor, idx},
            callback: WorkerA,
            owner: owner,
            depends_on: deps,
            activation: elem(resolved_activations, idx)
          }
        end
      end
    end

    property "start waves respect every owner and dependency edge and never exceed max_concurrency" do
      check all({specs, max_concurrency} <- dag_generator(), max_runs: 100) do
        assert {:ok, topology} = Topology.new(specs, max_concurrency: max_concurrency)

        plan = Topology.plan(topology)
        assert plan.stop_waves == []
        assert plan.conflicts == %{}
        assert plan.blocked == %{}

        # Every wave respects max_concurrency and is non-empty
        for wave <- plan.start_waves do
          assert wave != []
          assert length(wave) <= max_concurrency
        end

        planned_nodes = List.flatten(plan.start_waves)
        expected_eager = specs |> Enum.filter(&(&1.activation == :eager)) |> Enum.map(& &1.name)

        assert Enum.sort(planned_nodes) == Enum.sort(expected_eager)
        assert length(planned_nodes) == length(Enum.uniq(planned_nodes))

        positions = wave_index_map(plan.start_waves)

        for name <- planned_nodes do
          spec = Map.fetch!(topology.nodes, name)
          node_wave = Map.fetch!(positions, name)

          if spec.owner != :root do
            assert Map.fetch!(positions, spec.owner) < node_wave
          end

          for dep <- spec.depends_on do
            assert Map.fetch!(positions, dep) < node_wave
          end
        end
      end
    end

    property "partial observed states with conflicts respect transitive order, block dependents, and converge to empty when all running" do
      check all(
              {specs, max_concurrency} <- dag_generator(),
              states <-
                list_of(
                  frequency([
                    {5, constant(:absent)},
                    {4, constant(:running)},
                    {1, constant({:owner_conflict, %{owner: :other}})}
                  ]),
                  length: length(specs)
                ),
              max_runs: 100
            ) do
        topology = Topology.new!(specs, max_concurrency: max_concurrency)

        observed =
          specs
          |> Enum.map(& &1.name)
          |> Enum.zip(states)
          |> Map.new()

        plan = Topology.plan(topology, observed)
        planned = List.flatten(plan.start_waves)
        planned_set = MapSet.new(planned)
        positions = wave_index_map(plan.start_waves)

        for wave <- plan.start_waves do
          assert wave != []
          assert length(wave) <= max_concurrency
        end

        for name <- planned do
          assert Map.get(observed, name, :absent) == :absent
          refute Map.has_key?(plan.conflicts, name)
          refute Map.has_key?(plan.blocked, name)

          # Every ancestor of a planned node is non-conflicted and if planned, in an earlier wave
          ancestors = ancestors_of(topology.nodes, name)

          for anc <- ancestors do
            refute Map.has_key?(plan.conflicts, anc)

            if MapSet.member?(planned_set, anc) do
              assert Map.fetch!(positions, anc) < Map.fetch!(positions, name)
            end
          end
        end

        # All running -> empty plan
        all_running = Map.new(specs, fn s -> {s.name, :running} end)
        empty_plan = Topology.plan(topology, all_running)
        assert empty_plan.start_waves == []
        assert empty_plan.stop_waves == []
        assert empty_plan.empty? == true
      end
    end

    property "revision teardown stop_waves reverse every edge and respect max_concurrency" do
      check all({specs, max_concurrency} <- dag_generator(), max_runs: 100) do
        v1 = Topology.new!(specs, revision: 1, max_concurrency: max_concurrency)
        v2 = Topology.new!([], revision: 2, max_concurrency: max_concurrency)
        observed = Map.new(specs, fn s -> {s.name, :running} end)

        plan = Topology.plan(v2, observed, previous: v1)
        assert plan.start_waves == []

        for wave <- plan.stop_waves do
          assert wave != []
          assert length(wave) <= max_concurrency
        end

        stopped = List.flatten(plan.stop_waves)
        assert Enum.sort(stopped) == specs |> Enum.map(& &1.name) |> Enum.sort()

        positions = wave_index_map(plan.stop_waves)

        for spec <- specs do
          child_wave = Map.fetch!(positions, spec.name)

          if spec.owner != :root do
            assert child_wave < Map.fetch!(positions, spec.owner)
          end

          for dep <- spec.depends_on do
            assert child_wave < Map.fetch!(positions, dep)
          end
        end
      end
    end

    property "plan_ensure schedules only absent prerequisites of the target in valid wave order" do
      check all(
              {specs, max_concurrency} <- dag_generator(),
              target_idx <- integer(0..(length(specs) - 1)),
              states <- list_of(member_of([:running, :absent]), length: length(specs)),
              max_runs: 100
            ) do
        topology = Topology.new!(specs, max_concurrency: max_concurrency)
        target = Enum.at(specs, target_idx).name

        observed =
          specs
          |> Enum.map(& &1.name)
          |> Enum.zip(states)
          |> Map.new()

        assert {:ok, plan} = Topology.plan_ensure(topology, target, observed)
        assert plan.stop_waves == []

        closure = MapSet.put(ancestors_of(topology.nodes, target), target)

        expected =
          closure
          |> Enum.filter(&(Map.get(observed, &1, :absent) == :absent))
          |> Enum.sort()

        planned = List.flatten(plan.start_waves)
        assert Enum.sort(planned) == expected

        for wave <- plan.start_waves do
          assert wave != []
          assert length(wave) <= max_concurrency
        end

        positions = wave_index_map(plan.start_waves)
        planned_set = MapSet.new(planned)

        for name <- planned do
          for anc <- ancestors_of(topology.nodes, name) do
            if MapSet.member?(planned_set, anc) do
              assert Map.fetch!(positions, anc) < Map.fetch!(positions, name)
            end
          end
        end
      end
    end

    defp ancestors_of(nodes, name) do
      do_ancestors([name], nodes, MapSet.new())
      |> MapSet.delete(name)
    end

    defp do_ancestors([], _nodes, acc), do: acc

    defp do_ancestors([name | rest], nodes, acc) do
      if MapSet.member?(acc, name) do
        do_ancestors(rest, nodes, acc)
      else
        spec = Map.fetch!(nodes, name)

        prereqs =
          if spec.owner == :root, do: spec.depends_on, else: [spec.owner | spec.depends_on]

        do_ancestors(prereqs ++ rest, nodes, MapSet.put(acc, name))
      end
    end
  end
end
