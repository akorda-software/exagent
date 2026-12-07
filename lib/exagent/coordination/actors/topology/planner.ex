defmodule ExAgent.Coordination.Actors.Topology.Planner do
  @moduledoc false

  alias ExAgent.Coordination.Actors.Topology
  alias ExAgent.Coordination.Actors.Topology.Validator

  @type node_name :: Validator.node_name()
  @type observed_state :: Topology.observed_state()
  @type observed :: %{optional(node_name()) => observed_state()}

  @type plan :: %{
          revision: Topology.revision(),
          previous_revision: Topology.revision() | nil,
          start_waves: [[node_name()]],
          stop_waves: [[node_name()]],
          conflicts: %{optional(node_name()) => term()},
          uncertain: %{optional(node_name()) => term()},
          blocked: %{optional(node_name()) => [node_name()]},
          empty?: boolean()
        }

  @spec plan(Topology.t(), observed(), Topology.t() | nil) :: plan()
  def plan(%Topology{} = topology, observed, previous) do
    conflicts = collect_conflicts(observed)
    uncertain = for {name, {:uncertain, reason}} <- observed, into: %{}, do: {name, reason}
    unavailable = Map.merge(conflicts, uncertain)

    replaced_nodes =
      compute_replaced_nodes(topology, previous, observed, conflicts)

    stop_targets =
      compute_stop_targets(topology, previous, observed, conflicts, replaced_nodes)

    stop_waves =
      build_stop_waves(stop_targets, previous, topology.max_concurrency)

    eager_nodes =
      topology.nodes
      |> Enum.filter(fn {_name, spec} -> spec.activation == :eager end)
      |> Enum.map(&elem(&1, 0))

    eager_closure = transitive_closure(topology.nodes, eager_nodes)

    blocked =
      compute_blocked(topology.nodes, eager_closure, observed, unavailable, replaced_nodes)

    start_targets =
      eager_closure
      |> Enum.filter(fn name ->
        not Map.has_key?(conflicts, name) and
          not Map.has_key?(blocked, name) and
          needs_start?(name, observed, replaced_nodes)
      end)
      |> Map.new(&{&1, true})

    start_waves =
      build_start_waves(topology.nodes, eager_closure, start_targets, topology.max_concurrency)

    %{
      revision: topology.revision,
      previous_revision: if(previous, do: previous.revision, else: nil),
      start_waves: start_waves,
      stop_waves: stop_waves,
      conflicts: conflicts,
      uncertain: uncertain,
      blocked: blocked,
      empty?: start_waves == [] and stop_waves == []
    }
  end

  @spec plan_ensure(Topology.t(), node_name(), observed()) ::
          {:ok, plan()} | {:error, {:unknown_node, %{node: node_name()}}}
  def plan_ensure(%Topology{} = topology, name, observed) do
    if not Map.has_key?(topology.nodes, name) do
      {:error, {:unknown_node, %{node: name}}}
    else
      closure = transitive_closure(topology.nodes, [name])
      closure_set = Map.new(closure, &{&1, true})

      conflicts =
        observed
        |> Enum.reduce(%{}, fn
          {node, {:owner_conflict, info}}, acc ->
            if Map.has_key?(closure_set, node), do: Map.put(acc, node, info), else: acc

          _, acc ->
            acc
        end)

      uncertain =
        for name <- closure,
            {:uncertain, reason} <- [observed[name]],
            into: %{},
            do: {name, reason}

      unavailable = Map.merge(conflicts, uncertain)
      blocked = compute_blocked(topology.nodes, closure, observed, unavailable, %{})

      start_waves =
        if map_size(unavailable) > 0 do
          []
        else
          start_targets =
            closure
            |> Enum.filter(fn node ->
              Map.get(observed, node, :absent) == :absent
            end)
            |> Map.new(&{&1, true})

          build_start_waves(topology.nodes, closure, start_targets, topology.max_concurrency)
        end

      {:ok,
       %{
         revision: topology.revision,
         previous_revision: nil,
         start_waves: start_waves,
         stop_waves: [],
         conflicts: conflicts,
         uncertain: uncertain,
         blocked: blocked,
         empty?: start_waves == []
       }}
    end
  end

  defp collect_conflicts(observed) do
    Enum.reduce(observed, %{}, fn
      {name, {:owner_conflict, info}}, acc -> Map.put(acc, name, info)
      _, acc -> acc
    end)
  end

  # When a previous topology with a different revision is supplied, any running
  # node whose runtime definition changed (key, callback, input, owner, opts)
  # is marked for stop + restart, along with its running owned subtree from the
  # previous topology.
  defp compute_replaced_nodes(_topology, nil, _observed, _conflicts), do: %{}

  defp compute_replaced_nodes(
         %Topology{revision: rev},
         %Topology{revision: rev},
         _observed,
         _conflicts
       ),
       do: %{}

  defp compute_replaced_nodes(%Topology{} = topology, %Topology{} = previous, observed, conflicts) do
    directly_changed =
      Enum.reduce(topology.nodes, [], fn {name, spec}, acc ->
        case Map.fetch(previous.nodes, name) do
          {:ok, prev_spec} ->
            if runtime_changed?(prev_spec, spec) and
                 Map.get(observed, name, :absent) == :running and
                 not Map.has_key?(conflicts, name) do
              [name | acc]
            else
              acc
            end

          :error ->
            acc
        end
      end)

    directly_changed
    |> expand_owned_descendants(previous.nodes)
    |> Enum.filter(fn name ->
      Map.get(observed, name, :absent) == :running and not Map.has_key?(conflicts, name)
    end)
    |> Map.new(&{&1, true})
  end

  defp runtime_changed?(prev_spec, next_spec) do
    prev_spec.key !== next_spec.key or
      prev_spec.callback != next_spec.callback or
      prev_spec.input !== next_spec.input or
      prev_spec.owner != next_spec.owner or
      prev_spec.parent_policy != next_spec.parent_policy or
      prev_spec.opts != next_spec.opts
  end

  defp expand_owned_descendants([], _nodes), do: []

  defp expand_owned_descendants(roots, nodes) do
    children_by_owner =
      Enum.reduce(nodes, %{}, fn {name, spec}, acc ->
        case spec.owner do
          :root -> acc
          owner -> Map.update(acc, owner, [name], &[name | &1])
        end
      end)

    do_expand_owned(roots, children_by_owner, %{})
    |> Map.keys()
  end

  defp do_expand_owned([], _children_by_owner, visited), do: visited

  defp do_expand_owned([name | rest], children_by_owner, visited) do
    if Map.has_key?(visited, name) do
      do_expand_owned(rest, children_by_owner, visited)
    else
      children = Map.get(children_by_owner, name, [])
      do_expand_owned(children ++ rest, children_by_owner, Map.put(visited, name, true))
    end
  end

  defp compute_stop_targets(topology, _previous, observed, conflicts, replaced_nodes) do
    removed_running =
      observed
      |> Enum.reduce(%{}, fn
        {name, :running}, acc ->
          if not Map.has_key?(topology.nodes, name) and not Map.has_key?(conflicts, name) do
            Map.put(acc, name, true)
          else
            acc
          end

        _, acc ->
          acc
      end)

    Map.merge(removed_running, replaced_nodes)
  end

  defp build_stop_waves(stop_targets, _previous, _max_concurrency)
       when map_size(stop_targets) == 0,
       do: []

  defp build_stop_waves(stop_targets, nil, max_concurrency) do
    stop_targets
    |> Map.keys()
    |> Enum.sort()
    |> chunk_waves(max_concurrency)
  end

  defp build_stop_waves(stop_targets, %Topology{} = previous, max_concurrency) do
    stop_names = Map.keys(stop_targets)

    known_in_prev =
      stop_names
      |> Enum.filter(&Map.has_key?(previous.nodes, &1))
      |> Map.new(&{&1, true})

    unknown_in_prev =
      stop_names
      |> Enum.reject(&Map.has_key?(previous.nodes, &1))
      |> Enum.sort()

    known_waves =
      if map_size(known_in_prev) == 0 do
        []
      else
        # Compute layers across the full previous graph so transitive edges
        # through already-absent intermediate nodes are strictly preserved.
        previous.nodes
        |> Map.keys()
        |> topological_layers(previous.nodes)
        |> Enum.reverse()
        |> Enum.map(fn layer -> Enum.filter(layer, &Map.has_key?(known_in_prev, &1)) end)
        |> Enum.reject(&(&1 == []))
        |> Enum.flat_map(&chunk_waves(&1, max_concurrency))
      end

    unknown_waves =
      case unknown_in_prev do
        [] -> []
        list -> chunk_waves(list, max_concurrency)
      end

    unknown_waves ++ known_waves
  end

  defp needs_start?(name, observed, replaced_nodes) do
    Map.has_key?(replaced_nodes, name) or Map.get(observed, name, :absent) == :absent
  end

  defp compute_blocked(node_map, closure, observed, conflicts, replaced_nodes) do
    if map_size(conflicts) == 0 do
      %{}
    else
      conflict_causes =
        closure
        |> topological_layers(node_map)
        |> List.flatten()
        |> Enum.reduce(%{}, fn name, acc ->
          prereqs = node_map |> Map.fetch!(name) |> Validator.prerequisites()

          causes =
            Enum.reduce(prereqs, %{}, fn prereq, set ->
              set =
                if Map.has_key?(conflicts, prereq) do
                  Map.put(set, prereq, true)
                else
                  set
                end

              case Map.fetch(acc, prereq) do
                {:ok, inherited} -> Map.merge(set, inherited)
                :error -> set
              end
            end)

          if map_size(causes) > 0 do
            Map.put(acc, name, causes)
          else
            acc
          end
        end)

      Enum.reduce(conflict_causes, %{}, fn {name, causes}, acc ->
        if not Map.has_key?(conflicts, name) and needs_start?(name, observed, replaced_nodes) do
          Map.put(acc, name, causes |> Map.keys() |> Enum.sort())
        else
          acc
        end
      end)
    end
  end

  defp build_start_waves(_node_map, _closure, start_targets, _max_concurrency)
       when map_size(start_targets) == 0,
       do: []

  defp build_start_waves(node_map, closure, start_targets, max_concurrency) do
    # Layer across the full closure first so transitive ordering through
    # already-running nodes is preserved before filtering to `start_targets`.
    closure
    |> topological_layers(node_map)
    |> Enum.map(fn layer -> Enum.filter(layer, &Map.has_key?(start_targets, &1)) end)
    |> Enum.reject(&(&1 == []))
    |> Enum.flat_map(&chunk_waves(&1, max_concurrency))
  end

  def transitive_closure(node_map, seeds) do
    do_closure(seeds, node_map, %{})
    |> Map.keys()
    |> Enum.sort()
  end

  defp do_closure([], _node_map, visited), do: visited

  defp do_closure([name | rest], node_map, visited) do
    if Map.has_key?(visited, name) do
      do_closure(rest, node_map, visited)
    else
      prereqs = node_map |> Map.fetch!(name) |> Validator.prerequisites()
      do_closure(prereqs ++ rest, node_map, Map.put(visited, name, true))
    end
  end

  defp topological_layers([], _node_map), do: []

  defp topological_layers(names, node_map) do
    ordered = names |> Enum.uniq() |> Enum.sort()
    name_set = Map.new(ordered, &{&1, true})

    {adjacency, indegree} =
      Enum.reduce(ordered, {%{}, Map.new(ordered, &{&1, 0})}, fn name, {adj, indeg} ->
        prereqs =
          node_map
          |> Map.fetch!(name)
          |> Validator.prerequisites()
          |> Enum.filter(&Map.has_key?(name_set, &1))

        next_adj =
          Enum.reduce(prereqs, adj, fn prereq, acc ->
            Map.update(acc, prereq, [name], &[name | &1])
          end)

        next_indeg = Map.put(indeg, name, length(prereqs))
        {next_adj, next_indeg}
      end)

    do_layers(ordered, adjacency, indegree, [])
  end

  defp do_layers([], _adjacency, _indegree, acc), do: Enum.reverse(acc)

  defp do_layers(remaining, adjacency, indegree, acc) do
    ready =
      remaining
      |> Enum.filter(&(Map.fetch!(indegree, &1) == 0))
      |> Enum.sort()

    next_indegree =
      Enum.reduce(ready, indegree, fn node, acc_indeg ->
        Enum.reduce(Map.get(adjacency, node, []), acc_indeg, fn dependent, inner ->
          Map.update!(inner, dependent, &(&1 - 1))
        end)
      end)

    ready_set = Map.new(ready, &{&1, true})
    next_remaining = Enum.reject(remaining, &Map.has_key?(ready_set, &1))
    do_layers(next_remaining, adjacency, next_indegree, [ready | acc])
  end

  defp chunk_waves([], _max_concurrency), do: []
  defp chunk_waves(layer, max_concurrency), do: Enum.chunk_every(layer, max_concurrency)
end
