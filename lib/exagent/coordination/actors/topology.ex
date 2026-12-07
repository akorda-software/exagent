defmodule ExAgent.Coordination.Actors.Topology do
  @moduledoc stability: :candidate
  @moduledoc """
  Declarative process topology, wave planning and reconciliation for actor teams.

  **Stability — Candidate.**

  `ExAgent.Coordination.Actors.Topology` models a team of supervised actors as a
  validated directed acyclic graph of **processes** (not a generic workflow or
  FSM engine). Each node declares its unique team name, local actor key,
  activation seed (`callback` and `input`), single logical `:owner` (`:root` or
  another node), startup `:depends_on` prerequisites, `:activation` mode
  (`:eager` or `:lazy`), and lifecycle `:opts` forwarded verbatim to
  `ExAgent.Coordination.Actors.get_or_start/5`.

  ## Boundary validation

  All structural and capacity checks happen at construction (`new/2` / `new!/2`)
  before any process exists:

    * Malformed inputs, unknown/duplicate options, invalid option values, or
      reserved names (`:root`) raise `ArgumentError`.
    * Impossible graphs return `{:error, reason}` identifying the offending
      node and reason: duplicate names or actor keys, unknown `:owner` or
      `:depends_on` references, cycles across the combined `:owner` +
      `:depends_on` relation, `:eager` nodes owned by or depending on `:lazy`
      nodes (rejected explicitly rather than silently promoting `:lazy` nodes),
      and excesses of `:max_nodes`, `:max_edges`, or `:max_depth`.

  ## Pure planning

  `plan/3` and `plan_ensure/3` are pure functions over the validated topology
  and an observed state map (running, absent, conflicting or uncertain):

    * `start_waves` order owners and dependencies strictly before dependents and
      chunk every wave to at most `:max_concurrency` nodes.
    * `stop_waves` order removed (or revision-replaced) `:running` nodes in
      reverse prerequisite order (descendants and dependents before owners and
      prerequisites), using the `:previous` topology when provided.
    * Nodes in `{:owner_conflict, info}` are never started or stopped; they are
      reported in `conflicts` and any absent nodes that directly or transitively
      depend on them are omitted from `start_waves` and reported in `blocked`.
    * Nodes in `{:uncertain, reason}` fence dependents in the same way and
      are listed by name in `uncertain`.
    * Calling `plan/2` repeatedly with all eager nodes `:running` and no extra
      running nodes yields an empty plan (`empty?: true`).

  ## Node lifecycle options (`:opts`)

  Each node's `:opts` accepts the declarative lifecycle options of
  `ExAgent.Coordination.Actors.get_or_start/5`:

    * `:restart` — `:temporary`, or `:transient` for a node owned by `:root`
      (an adopted node must be `:temporary`)
    * `:idle_timeout` — `:infinity` or positive milliseconds
    * `:max_restarts` — non-negative integer
    * `:max_seconds` — positive seconds

  Ephemeral per-caller options such as `:attach` are rejected in a declarative
  topology specification. See [Reconcile a team of actors](actors.md#reconcile-a-team-of-actors)
  and [Compose subteams and keep the intent in a guardian](coordination-actors.md#compose-subteams-and-keep-the-intent-in-a-guardian).
  """

  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.Topology.{Planner, Reconciler, Validator}
  alias ExAgent.Options

  @default_revision 1
  @default_max_nodes 64
  @default_max_edges 256
  @default_max_depth 16
  @default_max_concurrency 8

  @topology_options [
    revision: @default_revision,
    max_nodes: @default_max_nodes,
    max_edges: @default_max_edges,
    max_depth: @default_max_depth,
    max_concurrency: @default_max_concurrency
  ]

  @plan_options [previous: nil]

  @node_keys [
    :name,
    :key,
    :callback,
    :input,
    :owner,
    :parent_policy,
    :depends_on,
    :activation,
    :opts
  ]
  @node_required [:name, :callback]
  @lifecycle_option_keys [:restart, :idle_timeout, :max_restarts, :max_seconds]

  @enforce_keys [
    :revision,
    :nodes,
    :max_nodes,
    :max_edges,
    :max_depth,
    :max_concurrency
  ]
  defstruct [
    :revision,
    :nodes,
    :max_nodes,
    :max_edges,
    :max_depth,
    :max_concurrency
  ]

  @type revision :: integer() | String.t()
  @type node_name :: atom() | String.t()
  @type activation :: :eager | :lazy
  @type observed_state :: :running | :absent | {:owner_conflict, term()} | {:uncertain, term()}
  @type observed :: %{optional(node_name()) => observed_state()}

  @type lifecycle_option ::
          {:restart, :temporary | :transient}
          | {:idle_timeout, :infinity | pos_integer()}
          | {:max_restarts, non_neg_integer()}
          | {:max_seconds, pos_integer()}

  @type node_spec :: %{
          name: node_name(),
          key: term(),
          callback: module(),
          input: term(),
          owner: :root | node_name(),
          parent_policy: ExAgent.Coordination.Actor.parent_policy(),
          depends_on: [node_name()],
          activation: activation(),
          opts: [lifecycle_option()]
        }

  @type node_input :: map() | keyword()

  @type option ::
          {:revision, revision()}
          | {:max_nodes, pos_integer()}
          | {:max_edges, non_neg_integer()}
          | {:max_depth, pos_integer()}
          | {:max_concurrency, pos_integer()}

  @type plan_option :: {:previous, t() | nil}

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

  @type plan :: %{
          revision: revision(),
          previous_revision: revision() | nil,
          start_waves: [[node_name()]],
          stop_waves: [[node_name()]],
          conflicts: %{optional(node_name()) => term()},
          uncertain: %{optional(node_name()) => term()},
          blocked: %{optional(node_name()) => [node_name()]},
          empty?: boolean()
        }

  @type t :: %__MODULE__{
          revision: revision(),
          nodes: %{optional(node_name()) => node_spec()},
          max_nodes: pos_integer(),
          max_edges: non_neg_integer(),
          max_depth: pos_integer(),
          max_concurrency: pos_integer()
        }

  @doc validated_options: {@topology_options, []}
  @doc """
  Builds and validates a team actor topology from a list of node definitions.

  Invalid option names, shapes, or types raise `ArgumentError`. Impossible
  graphs return `{:error, reason}` identifying the offending `:node` and
  details.

  ## Options

    * `:revision` — integer or non-empty opaque binary (default `#{@default_revision}`).
    * `:max_nodes` — positive integer cap on nodes (default `#{@default_max_nodes}`).
    * `:max_edges` — non-negative integer cap on unique prerequisite edges (default `#{@default_max_edges}`).
    * `:max_depth` — positive integer cap on longest prerequisite chain length (default `#{@default_max_depth}`).
    * `:max_concurrency` — positive integer cap on each planned wave size (default `#{@default_max_concurrency}`).
  """
  @spec new([node_input()], [option()]) :: {:ok, t()} | {:error, validation_error()}
  def new(nodes, opts \\ []) do
    validated_opts = validate_topology_opts!(opts)

    unless is_list(nodes) do
      raise ArgumentError, "topology nodes must be a list"
    end

    normalized_nodes = Enum.map(nodes, &normalize_node!/1)

    limits = %{
      max_nodes: Keyword.fetch!(validated_opts, :max_nodes),
      max_edges: Keyword.fetch!(validated_opts, :max_edges),
      max_depth: Keyword.fetch!(validated_opts, :max_depth),
      max_concurrency: Keyword.fetch!(validated_opts, :max_concurrency)
    }

    case Validator.validate(normalized_nodes, limits) do
      {:ok, node_map} ->
        {:ok,
         %__MODULE__{
           revision: Keyword.fetch!(validated_opts, :revision),
           nodes: node_map,
           max_nodes: limits.max_nodes,
           max_edges: limits.max_edges,
           max_depth: limits.max_depth,
           max_concurrency: limits.max_concurrency
         }}

      {:error, _reason} = error ->
        error
    end
  end

  @doc validated_options: {@topology_options, []}
  @doc """
  Builds and validates a team actor topology, raising `ArgumentError` on any
  option or graph validation error.
  """
  @spec new!([node_input()], [option()]) :: t()
  def new!(nodes, opts \\ []) do
    case new(nodes, opts) do
      {:ok, topology} -> topology
      {:error, reason} -> raise ArgumentError, format_validation_error(reason)
    end
  end

  @doc validated_options: {@plan_options, []}
  @doc """
  Computes a pure reconciliation plan of ordered start and stop waves against
  the observed actor states.

  `observed` maps node names to `:running`, `:absent`, or
  `{:owner_conflict, info}` or `{:uncertain, reason}`. Omitted nodes are treated as `:absent`.

  ## Options

    * `:previous` — optional `%ExAgent.Coordination.Actors.Topology{}` from a
      prior revision. When supplied, removed `:running` nodes are ordered into
      `stop_waves` in reverse prerequisite order of `:previous` (descendants and
      dependents before owners and prerequisites). If `previous.revision !=
      topology.revision`, any `:running` node whose runtime specification
      (`:key`, `:callback`, `:input`, `:owner`, `:parent_policy` or `:opts`) changed is also
      scheduled for teardown (together with its running owned subtree) and
      re-activation.
  """
  @spec plan(t(), observed(), [plan_option()]) :: plan()
  def plan(%__MODULE__{} = topology, observed \\ %{}, opts \\ []) do
    validate_observed!(observed)
    validated_opts = validate_plan_opts!(opts)
    previous = Keyword.fetch!(validated_opts, :previous)
    Planner.plan(topology, observed, previous)
  end

  @doc """
  Computes the minimal pure plan required to activate `name` (typically a
  `:lazy` node) and any of its absent transitive prerequisites.

  Returns `{:error, {:unknown_node, %{node: name}}}` when `name` is not declared
  in `topology`. If `name` or any of its prerequisites is in
  `{:owner_conflict, info}`, no start waves are planned and `conflicts` and
  `blocked` report the cause.
  """
  @spec plan_ensure(t(), node_name(), observed()) ::
          {:ok, plan()} | {:error, {:unknown_node, %{node: node_name()}}}
  def plan_ensure(%__MODULE__{} = topology, name, observed \\ %{}) do
    unless valid_node_name?(name) do
      raise ArgumentError,
            "invalid topology node name: expected a non-reserved atom or non-empty binary"
    end

    validate_observed!(observed)
    Planner.plan_ensure(topology, name, observed)
  end

  @type report :: %{
          optional(:reason) => term(),
          revision: revision(),
          applied_revision: revision() | nil | :uncertain,
          confirmed: [node_name()],
          pending: [node_name()],
          uncertain: %{optional(node_name()) => term()},
          conflicts: %{optional(node_name()) => term()},
          failures: %{optional(node_name()) => term()},
          steps: [{:start | :stop, node_name()}]
        }

  @doc """
  Applies the reverse stop waves followed by eager start waves in the caller.
  Each actor ID is `{root_id, node.key}` in the runtime partition. Owned nodes
  are adopted under the tag `{:topology, node.name}`. Their `:parent_policy`
  defaults to `:stop` and governs loss of the owner. Only roots accept
  `restart: :transient`; adopted nodes use the existing temporary adoption semantics.

  The runtime keeps the applied specification and in-flight receipts per team
  until runtime restart. Supply `:expected_revision` for compare-and-set
  (`nil` for first application), `:previous` for the previous specification
  (defaults to the last applied one), and `:timeout` in positive milliseconds
  for the whole call (defaults to the runtime timeout). An overlapping writer,
  a stale revision or incompatible partial intent returns `{:error, {:conflict, details}}`.

  Success returns `{:ok, report}`. A partial run returns `{:error, report}`
  with confirmed and pending node names, uncertainty and failures by name,
  and confirmed steps in wave order. Submit the same intent again to observe
  an unconfirmed action. A stop is confirmed by the original PID's exit and
  a start by the expected live ownership. Unresolved actions block further
  waves. The applied revision advances only after all required waves succeed.
  If the final revision acknowledgement is lost, the report gives
  `applied_revision: :uncertain`. Repeat the precondition to check the revision.

  A live node whose owner, callback or lifecycle options differ from its spec
  is reported under `conflicts` as `%{expected: ..., observed: ...}` (for
  example `{:lifecycle, options}` on both sides) and left untouched. Adoption
  is bounded by the owner's `:max_resources` only. If the owner cannot adopt a
  node this call started, the node is stopped after checking its PID and
  incarnation, and the reason is reported under `failures`. An unconfirmed stop
  leaves the node under `uncertain` as `{:withdraw, :stop_unconfirmed}`.
  A node that was already running as a root is a conflict and is never stopped.

  A topology with no nodes stops the whole team and forgets it: the report
  gives `applied_revision: nil`, and the next call uses `expected_revision: nil`.
  A node with a finite `:idle_timeout` requires the runtime's
  `:checkpoint_store`; otherwise this function raises `ArgumentError`.
  A struct that names the started runtime's `:registry` and `:supervisor` is
  enough: the runtime's own configuration applies.

      team = Topology.new!([
        [name: :index, callback: IndexActor],
        [name: :inspector, callback: InspectorActor, owner: :index, activation: :lazy]
      ], revision: 1)

      {:ok, _} = Topology.reconcile(runtime, account_id, team, expected_revision: nil)
      {:ok, _} = Topology.ensure_node(runtime, account_id, team, :inspector)
  """
  @spec reconcile(%Actors{}, term(), t(), keyword()) :: {:ok, report()} | {:error, term()}
  def reconcile(%Actors{} = runtime, root_id, %__MODULE__{} = topology, opts \\ []),
    do: Reconciler.run(runtime, root_id, topology, :reconcile, opts)

  @doc """
  Ensures the named node and its transitive prerequisites. Accepts the same
  deadline and revision precondition as `reconcile/4`. Ensuring a subset
  leaves the team's applied revision in place.
  """
  @spec ensure_node(%Actors{}, term(), t(), node_name(), keyword()) ::
          {:ok, report()} | {:error, term()}
  def ensure_node(%Actors{} = runtime, root_id, %__MODULE__{} = topology, name, opts \\ []),
    do: Reconciler.run(runtime, root_id, topology, {:ensure, name}, opts)

  @doc """
  Returns a map of node names to observed states relative to their declared owner.
  Includes outstanding uncertain removals, even when absent from the new specification.
  Foreign owners are identified by actor ID and resource tag.
  """
  @spec status(%Actors{}, term(), t()) :: observed() | {:error, term()}
  def status(%Actors{} = runtime, root_id, %__MODULE__{} = topology),
    do: Reconciler.status(runtime, root_id, topology)

  @doc "Fetches a normalized node specification by name."
  @spec fetch_node(t(), node_name()) :: {:ok, node_spec()} | :error
  def fetch_node(%__MODULE__{nodes: nodes}, name), do: Map.fetch(nodes, name)

  @doc "Returns all normalized node specifications sorted deterministically by name."
  @spec nodes(t()) :: [node_spec()]
  def nodes(%__MODULE__{nodes: nodes}) do
    nodes
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(&Map.fetch!(nodes, &1))
  end

  @doc "Returns the number of declared nodes in the topology."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{nodes: nodes}), do: map_size(nodes)

  @doc "Returns the sorted names of nodes owned directly by `:root`."
  @spec roots(t()) :: [node_name()]
  def roots(%__MODULE__{nodes: nodes}) do
    nodes
    |> Enum.filter(fn {_name, spec} -> spec.owner == :root end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc "Returns the sorted names of nodes directly owned by `owner`."
  @spec owned_children(t(), :root | node_name()) :: [node_name()]
  def owned_children(%__MODULE__{nodes: nodes}, owner) do
    nodes
    |> Enum.filter(fn {_name, spec} -> spec.owner == owner end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc "Returns the sorted direct `:depends_on` prerequisites of `name`."
  @spec dependencies_of(t(), node_name()) :: [node_name()]
  def dependencies_of(%__MODULE__{nodes: nodes}, name) do
    case Map.fetch(nodes, name) do
      {:ok, %{depends_on: deps}} -> Enum.sort(deps)
      :error -> []
    end
  end

  defp validate_topology_opts!(opts) do
    label = "topology"
    validated = Options.validate!(opts, label, @topology_options)

    revision = Keyword.fetch!(validated, :revision)
    max_nodes = Keyword.fetch!(validated, :max_nodes)
    max_edges = Keyword.fetch!(validated, :max_edges)
    max_depth = Keyword.fetch!(validated, :max_depth)
    max_concurrency = Keyword.fetch!(validated, :max_concurrency)

    Options.check!(
      is_integer(revision) or (is_binary(revision) and byte_size(revision) > 0),
      label,
      :revision,
      "an integer or non-empty binary"
    )

    Options.check!(positive_integer?(max_nodes), label, :max_nodes, "a positive integer")

    Options.check!(
      is_integer(max_edges) and max_edges >= 0,
      label,
      :max_edges,
      "a non-negative integer"
    )

    Options.check!(positive_integer?(max_depth), label, :max_depth, "a positive integer")

    Options.check!(
      positive_integer?(max_concurrency),
      label,
      :max_concurrency,
      "a positive integer"
    )

    validated
  end

  defp validate_plan_opts!(opts) do
    label = "topology plan"
    validated = Options.validate!(opts, label, @plan_options)
    previous = Keyword.fetch!(validated, :previous)

    Options.check!(
      is_nil(previous) or match?(%__MODULE__{}, previous),
      label,
      :previous,
      "nil or an ExAgent.Coordination.Actors.Topology struct"
    )

    validated
  end

  defp normalize_node!(spec) when is_list(spec) do
    validated = Options.validate!(spec, "topology node", @node_keys, @node_required)
    build_node!(Map.new(validated))
  end

  defp normalize_node!(spec) when is_map(spec) and not is_struct(spec) do
    keys = Map.keys(spec)
    unknown = Enum.reject(keys, &(&1 in @node_keys))

    unless unknown == [] do
      raise ArgumentError, "unknown or duplicate topology node options: #{inspect(unknown)}"
    end

    missing = Enum.reject(@node_required, &Map.has_key?(spec, &1))

    unless missing == [] do
      raise ArgumentError, "missing required topology node options: #{inspect(missing)}"
    end

    build_node!(spec)
  end

  defp normalize_node!(_other) do
    raise ArgumentError, "topology node definition must be a map or keyword list"
  end

  defp build_node!(map) do
    label = "topology node"
    name = Map.fetch!(map, :name)

    Options.check!(
      valid_node_name?(name),
      label,
      :name,
      "a non-reserved atom (not nil, boolean, or :root) or non-empty binary"
    )

    key =
      if Map.has_key?(map, :key) do
        Map.fetch!(map, :key)
      else
        name
      end

    Options.check!(not is_nil(key), label, :key, "a non-nil actor key")

    callback = Map.fetch!(map, :callback)
    Options.check!(valid_module?(callback), label, :callback, "a module atom")

    input = Map.get(map, :input, nil)

    owner = Map.get(map, :owner, :root)

    Options.check!(
      owner == :root or valid_node_name?(owner),
      label,
      :owner,
      ":root or a valid node name"
    )

    depends_on = Map.get(map, :depends_on, [])

    Options.check!(
      is_list(depends_on) and Enum.all?(depends_on, &valid_node_name?/1),
      label,
      :depends_on,
      "a list of valid node names"
    )

    activation = Map.get(map, :activation, :eager)

    Options.check!(
      activation in [:eager, :lazy],
      label,
      :activation,
      ":eager or :lazy"
    )

    lifecycle_opts = Map.get(map, :opts, [])
    validate_lifecycle_opts!(lifecycle_opts)

    Options.check!(
      owner == :root or lifecycle_opts[:restart] != :transient,
      label,
      :restart,
      ":temporary for an owned node"
    )

    policy = Map.get(map, :parent_policy, :stop)

    Options.check!(
      policy in [:stop, :continue, :emit_orphan],
      label,
      :parent_policy,
      ":stop, :continue or :emit_orphan"
    )

    %{
      name: name,
      key: key,
      callback: callback,
      input: input,
      owner: owner,
      parent_policy: policy,
      depends_on: Enum.uniq(depends_on),
      activation: activation,
      opts: lifecycle_opts
    }
  end

  defp validate_lifecycle_opts!(opts) do
    label = "topology node lifecycle"
    Options.validate!(opts, label, @lifecycle_option_keys)

    if Keyword.has_key?(opts, :restart) do
      Options.check!(
        Keyword.fetch!(opts, :restart) in [:temporary, :transient],
        label,
        :restart,
        ":temporary or :transient"
      )
    end

    if Keyword.has_key?(opts, :idle_timeout) do
      timeout = Keyword.fetch!(opts, :idle_timeout)

      Options.check!(
        timeout == :infinity or positive_integer?(timeout),
        label,
        :idle_timeout,
        ":infinity or positive milliseconds"
      )
    end

    if Keyword.has_key?(opts, :max_restarts) do
      restarts = Keyword.fetch!(opts, :max_restarts)

      Options.check!(
        is_integer(restarts) and restarts >= 0,
        label,
        :max_restarts,
        "a non-negative integer"
      )
    end

    if Keyword.has_key?(opts, :max_seconds) do
      Options.check!(
        positive_integer?(Keyword.fetch!(opts, :max_seconds)),
        label,
        :max_seconds,
        "positive seconds"
      )
    end

    :ok
  end

  defp validate_observed!(observed) when is_map(observed) and not is_struct(observed) do
    Enum.each(observed, fn {name, state} ->
      unless valid_node_name?(name) do
        raise ArgumentError,
              "invalid observed topology node name: expected a non-reserved atom or non-empty binary"
      end

      unless valid_observed_state?(state) do
        raise ArgumentError,
              "invalid observed state for node #{inspect(name)}: expected :running, :absent, {:owner_conflict, info} or {:uncertain, reason}"
      end
    end)

    :ok
  end

  defp validate_observed!(_other) do
    raise ArgumentError, "topology observed state must be a map"
  end

  defp valid_observed_state?(:running), do: true
  defp valid_observed_state?(:absent), do: true
  defp valid_observed_state?({:owner_conflict, _info}), do: true
  defp valid_observed_state?({:uncertain, _reason}), do: true
  defp valid_observed_state?(_other), do: false

  defp valid_node_name?(name) when is_atom(name) and name not in [nil, true, false, :root],
    do: true

  defp valid_node_name?(name) when is_binary(name) and byte_size(name) > 0, do: true
  defp valid_node_name?(_other), do: false

  defp valid_module?(mod), do: is_atom(mod) and mod not in [nil, true, false]

  defp positive_integer?(n), do: is_integer(n) and n > 0

  defp format_validation_error({:duplicate_name, %{node: node}}),
    do: "invalid topology: duplicate node name #{inspect(node)}"

  defp format_validation_error(
         {:duplicate_key, %{node: node, existing_node: existing, key: key}}
       ),
       do:
         "invalid topology: node #{inspect(node)} duplicates actor key #{inspect(key)} already used by #{inspect(existing)}"

  defp format_validation_error({:max_nodes_exceeded, %{node: node, count: count, limit: limit}}),
    do: "invalid topology: node #{inspect(node)} exceeds max_nodes limit (#{count} > #{limit})"

  defp format_validation_error({:unknown_owner, %{node: node, owner: owner}}),
    do: "invalid topology: node #{inspect(node)} references unknown owner #{inspect(owner)}"

  defp format_validation_error({:unknown_dependency, %{node: node, dependency: dep}}),
    do: "invalid topology: node #{inspect(node)} references unknown dependency #{inspect(dep)}"

  defp format_validation_error({:max_edges_exceeded, %{node: node, count: count, limit: limit}}),
    do: "invalid topology: node #{inspect(node)} exceeds max_edges limit (#{count} > #{limit})"

  defp format_validation_error({:cycle, %{node: node, path: path}}),
    do: "invalid topology: cycle detected at node #{inspect(node)} (#{inspect(path)})"

  defp format_validation_error({:max_depth_exceeded, %{node: node, depth: depth, limit: limit}}),
    do: "invalid topology: node #{inspect(node)} exceeds max_depth limit (#{depth} > #{limit})"

  defp format_validation_error(
         {:eager_depends_on_lazy, %{node: node, dependency: dep, relation: relation}}
       ),
       do:
         "invalid topology: eager node #{inspect(node)} cannot have #{relation} lazy node #{inspect(dep)}"
end
