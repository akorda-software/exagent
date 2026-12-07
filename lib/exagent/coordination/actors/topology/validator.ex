defmodule ExAgent.Coordination.Actors.Topology.Validator do
  @moduledoc false

  @type node_name :: atom() | String.t()

  @type node_spec :: %{
          name: node_name(),
          key: term(),
          callback: module(),
          input: term(),
          owner: :root | node_name(),
          depends_on: [node_name()],
          activation: :eager | :lazy,
          opts: keyword()
        }

  @type limits :: %{
          max_nodes: pos_integer(),
          max_edges: non_neg_integer(),
          max_depth: pos_integer(),
          max_concurrency: pos_integer()
        }

  @type validation_error ::
          {:duplicate_name, %{node: node_name()}}
          | {:duplicate_key, %{node: node_name(), existing_node: node_name(), key: term()}}
          | {:max_nodes_exceeded,
             %{node: node_name(), count: pos_integer(), limit: pos_integer()}}
          | {:unknown_owner, %{node: node_name(), owner: node_name()}}
          | {:unknown_dependency, %{node: node_name(), dependency: node_name()}}
          | {:max_edges_exceeded,
             %{node: node_name(), count: pos_integer(), limit: non_neg_integer()}}
          | {:cycle, %{node: node_name(), path: [node_name()]}}
          | {:max_depth_exceeded,
             %{node: node_name(), depth: pos_integer(), limit: pos_integer()}}
          | {:eager_depends_on_lazy,
             %{node: node_name(), dependency: node_name(), relation: :owner | :depends_on}}

  @spec validate([node_spec()], limits()) ::
          {:ok, %{optional(node_name()) => node_spec()}} | {:error, validation_error()}
  def validate(nodes, limits) when is_list(nodes) and is_map(limits) do
    with {:ok, node_map} <- index_unique_nodes(nodes),
         :ok <- check_max_nodes(nodes, limits.max_nodes),
         :ok <- check_references(nodes, node_map),
         :ok <- check_max_edges(nodes, limits.max_edges),
         :ok <- check_acyclic(nodes, node_map),
         :ok <- check_max_depth(nodes, node_map, limits.max_depth),
         :ok <- check_eager_lazy(nodes, node_map) do
      {:ok, node_map}
    end
  end

  @spec prerequisites(node_spec()) :: [node_name()]
  def prerequisites(%{owner: :root, depends_on: deps}), do: deps

  def prerequisites(%{owner: owner, depends_on: deps}) do
    if owner in deps, do: deps, else: [owner | deps]
  end

  defp index_unique_nodes(nodes) do
    Enum.reduce_while(nodes, {:ok, %{}, %{}}, fn node, {:ok, by_name, by_key} ->
      cond do
        Map.has_key?(by_name, node.name) ->
          {:halt, {:error, {:duplicate_name, %{node: node.name}}}}

        Map.has_key?(by_key, node.key) ->
          existing = Map.fetch!(by_key, node.key)

          {:halt,
           {:error, {:duplicate_key, %{node: node.name, existing_node: existing, key: node.key}}}}

        true ->
          {:cont, {:ok, Map.put(by_name, node.name, node), Map.put(by_key, node.key, node.name)}}
      end
    end)
    |> case do
      {:ok, by_name, _by_key} -> {:ok, by_name}
      {:error, _} = error -> error
    end
  end

  defp check_max_nodes(nodes, max_nodes) do
    count = length(nodes)

    if count > max_nodes do
      offender = Enum.at(nodes, max_nodes)
      {:error, {:max_nodes_exceeded, %{node: offender.name, count: count, limit: max_nodes}}}
    else
      :ok
    end
  end

  defp check_references(nodes, node_map) do
    Enum.reduce_while(nodes, :ok, fn node, :ok ->
      case check_node_references(node, node_map) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp check_node_references(%{name: name, owner: owner, depends_on: deps}, node_map) do
    cond do
      owner != :root and not Map.has_key?(node_map, owner) ->
        {:error, {:unknown_owner, %{node: name, owner: owner}}}

      true ->
        case Enum.find(deps, &(not Map.has_key?(node_map, &1))) do
          nil -> :ok
          missing -> {:error, {:unknown_dependency, %{node: name, dependency: missing}}}
        end
    end
  end

  defp check_max_edges(nodes, max_edges) do
    {total_edges, offender} =
      Enum.reduce(nodes, {0, nil}, fn node, {acc, first_offender} ->
        edge_count = length(prerequisites(node))
        next_total = acc + edge_count

        next_offender =
          if is_nil(first_offender) and next_total > max_edges do
            node.name
          else
            first_offender
          end

        {next_total, next_offender}
      end)

    if is_nil(offender) do
      :ok
    else
      {:error, {:max_edges_exceeded, %{node: offender, count: total_edges, limit: max_edges}}}
    end
  end

  defp check_acyclic(nodes, node_map) do
    Enum.reduce_while(nodes, {:ok, %{}}, fn %{name: name}, {:ok, visited} ->
      if Map.has_key?(visited, name) do
        {:cont, {:ok, visited}}
      else
        case dfs_cycle(name, node_map, [], %{}, visited) do
          {:ok, next_visited} -> {:cont, {:ok, next_visited}}
          {:error, _} = error -> {:halt, error}
        end
      end
    end)
    |> case do
      {:ok, _visited} -> :ok
      {:error, _} = error -> error
    end
  end

  # Follows prerequisite edges (node -> prereq). When a back-edge to a node `p`
  # currently on the DFS stack is found, `stack` holds `[..., p, ...]` with the
  # most recently visited node at the head, so `[p | take_while(stack, != p)] ++ [p]`
  # lists the cycle in start-order (`prereq -> dependent`).
  defp dfs_cycle(name, node_map, stack, visiting, visited) do
    next_stack = [name | stack]
    next_visiting = Map.put(visiting, name, true)
    prereqs = node_map |> Map.fetch!(name) |> prerequisites() |> Enum.sort()

    Enum.reduce_while(prereqs, {:ok, visited}, fn prereq, {:ok, acc_visited} ->
      cond do
        Map.has_key?(next_visiting, prereq) ->
          segment = Enum.take_while(next_stack, &(&1 != prereq))
          path = [prereq | segment] ++ [prereq]
          {:halt, {:error, {:cycle, %{node: prereq, path: path}}}}

        Map.has_key?(acc_visited, prereq) ->
          {:cont, {:ok, acc_visited}}

        true ->
          case dfs_cycle(prereq, node_map, next_stack, next_visiting, acc_visited) do
            {:ok, updated_visited} -> {:cont, {:ok, updated_visited}}
            {:error, _} = error -> {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, final_visited} -> {:ok, Map.put(final_visited, name, true)}
      {:error, _} = error -> error
    end
  end

  defp check_max_depth([], _node_map, _max_depth), do: :ok

  defp check_max_depth(nodes, node_map, max_depth) do
    depths =
      Enum.reduce(nodes, %{}, fn %{name: name}, memo ->
        {_depth, updated_memo} = compute_depth(name, node_map, memo)
        updated_memo
      end)

    {deepest_node, deepest_depth} =
      Enum.reduce(nodes, {nil, 0}, fn %{name: name}, {best_node, best_depth} ->
        depth = Map.fetch!(depths, name)

        if depth > best_depth do
          {name, depth}
        else
          {best_node, best_depth}
        end
      end)

    if deepest_depth > max_depth do
      {:error,
       {:max_depth_exceeded, %{node: deepest_node, depth: deepest_depth, limit: max_depth}}}
    else
      :ok
    end
  end

  defp compute_depth(name, node_map, memo) do
    case Map.fetch(memo, name) do
      {:ok, depth} ->
        {depth, memo}

      :error ->
        prereqs = node_map |> Map.fetch!(name) |> prerequisites()

        {depth, updated_memo} =
          case prereqs do
            [] ->
              {1, memo}

            _ ->
              {max_prereq, next_memo} =
                Enum.reduce(prereqs, {0, memo}, fn prereq, {acc_max, acc_memo} ->
                  {prereq_depth, m} = compute_depth(prereq, node_map, acc_memo)
                  {max(acc_max, prereq_depth), m}
                end)

              {max_prereq + 1, next_memo}
          end

        {depth, Map.put(updated_memo, name, depth)}
    end
  end

  defp check_eager_lazy(nodes, node_map) do
    Enum.reduce_while(nodes, :ok, fn node, :ok ->
      case check_node_eager_lazy(node, node_map) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp check_node_eager_lazy(%{activation: :lazy}, _node_map), do: :ok

  defp check_node_eager_lazy(
         %{activation: :eager, name: name, owner: owner, depends_on: deps},
         node_map
       ) do
    cond do
      owner != :root and Map.fetch!(node_map, owner).activation == :lazy ->
        {:error, {:eager_depends_on_lazy, %{node: name, dependency: owner, relation: :owner}}}

      true ->
        case Enum.find(deps, &(Map.fetch!(node_map, &1).activation == :lazy)) do
          nil ->
            :ok

          lazy_dep ->
            {:error,
             {:eager_depends_on_lazy, %{node: name, dependency: lazy_dep, relation: :depends_on}}}
        end
    end
  end
end
