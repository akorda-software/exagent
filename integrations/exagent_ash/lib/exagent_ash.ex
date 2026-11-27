defmodule ExAgentAsh do
  @moduledoc stability: :candidate
  @moduledoc """
  Build `ExAgent.Tool` definitions for public Ash 3 actions.

  The host supplies `%{actor: actor, tenant: tenant}` in `RunContext.deps`.
  Use explicit `nil` values for anonymous actors or non-tenant resources.
  Ash authorization is enabled for the action and any record lookup.

  Durable approval covers the tool arguments. Ash uses the actor and
  tenant supplied on resume, so an authorized actor can write in a
  different tenant if the worker changes `deps.tenant`. Resolve the
  tenant from the continuation's authorized host scope and check the
  actor before resuming.

  An Ash input already invalid before action execution becomes a fixed
  `:tool_error`. An error returned by a dispatched write remains uncertain.
  """

  alias Ash.Resource.Info
  alias ExAgent.{Options, RunContext, Tool}
  alias ExAgentAsh.Schema
  @label "ExAgentAsh.from_action"
  @batch_label "ExAgentAsh.tools"

  @doc """
  Build tools for the public actions of a domain or an explicit action list.

  Passing a domain offers every public action on its registered resources.
  Pass a list of `{resource, action}` or `{resource, action, from_action_options}`
  tuples to control what the model can call and customise the tool names.

      ExAgentAsh.tools([
        {MyApp.Catalog.Item, :find_by_sku},
        {MyApp.Catalog.Item, :archive, name: "archive_item"}
      ])

  Writes require approval by default. Set `:requires_approval` in the batch
  options to change the default for writes, or in an entry to override it
  for that action. Reads only require approval when an entry requests it.
  Private actions, unsupported schemas and duplicate tool names raise
  `ArgumentError`.
  """
  @spec tools(module() | [{module(), atom()} | {module(), atom(), keyword()}], keyword()) ::
          [Tool.t()]
  def tools(domain_or_actions, opts \\ []) do
    [requires_approval: approve_writes?] =
      Options.validate!(opts, @batch_label, requires_approval: true)

    Options.check!(is_boolean(approve_writes?), @batch_label, :requires_approval, "a boolean")

    tools =
      case domain_or_actions do
        actions when is_list(actions) ->
          Enum.map(actions, fn
            {resource, action} ->
              build_tool(resource, action, [], nil, approve_writes?)

            {resource, action, action_opts} ->
              build_tool(resource, action, action_opts, nil, approve_writes?)

            _ ->
              raise ArgumentError, "expected {resource, action} or {resource, action, opts}"
          end)

        domain ->
          Options.check!(
            Spark.Dsl.is?(domain, Ash.Domain),
            @batch_label,
            :domain,
            "an Ash domain or a list of Ash actions"
          )

          for resource <- Ash.Domain.Info.resources(domain),
              %{public?: true, name: action} <- Info.actions(resource) do
            build_tool(resource, action, [], domain, approve_writes?)
          end
      end

    names = Enum.map(tools, & &1.name)
    if names != Enum.uniq(names), do: raise(ArgumentError, "Ash tools must have unique names")

    tools
  end

  @doc """
  Build a tool for a public action. Raises `ArgumentError` for unsupported
  action definitions or option values.

  The schema exposes public action arguments and accepted public writable
  attributes under `"input"`. Update and destroy also require a
  `"primary_key"` object. The lookup uses the primary read action unless a
  different one is selected with `:read_action`.

  Set `:name`, `:description` or `:requires_approval` as needed. This
  constructor defaults to `requires_approval: false`. For a write,
  `:reconcile` accepts a read-only arity-one `t:ExAgent.Tool.reconciler/0`
  callback. Bind its actor and tenant from host-authorized scope. A
  dispatched C7 key is available under `[:exagent, :idempotency_key]`
  in the action context.
  Read actions have `effect: :read`. All other actions have `effect: :write`.
  """
  @spec from_action(module(), atom(), keyword()) :: Tool.t()
  def from_action(resource, action_name, opts \\ []),
    do: build_tool(resource, action_name, opts, nil, false)

  defp build_tool(resource, action_name, opts, domain, approve_writes?) do
    opts =
      Options.validate!(opts, @label, [
        :name,
        :description,
        :read_action,
        :reconcile,
        :requires_approval
      ])

    Options.check!(
      is_atom(resource) and Info.resource?(resource),
      @label,
      :resource,
      "an Ash resource"
    )

    action = if is_atom(action_name), do: Info.action(resource, action_name)
    Options.check!(match?(%{public?: true}, action), @label, :action, "a public Ash action")
    Options.check!(is_atom(opts[:read_action]), @label, :read_action, "an Ash action name or nil")

    reconcile = opts[:reconcile]

    Options.check!(
      is_nil(reconcile) or (action.type != :read and is_function(reconcile, 1)),
      @label,
      :reconcile,
      "a one-argument outcome lookup for a write action"
    )

    {keys, read_action} = record_lookup!(resource, action, opts[:read_action])
    name = Keyword.get_lazy(opts, :name, fn -> default_name(resource, action_name) end)
    description = Keyword.get(opts, :description, action.description || "Run #{name}")
    effect = if action.type == :read, do: :read, else: :write

    Tool.new(
      name: name,
      description: description,
      requires_approval:
        Keyword.get(opts, :requires_approval, effect == :write and approve_writes?),
      parameters_json_schema: Schema.for_action(resource, action, keys),
      effect: effect,
      reconcile: reconcile,
      call: fn ctx, args -> execute(ctx, args, resource, action, keys, read_action, domain) end
    )
  end

  defp default_name(resource, action) do
    resource_name = resource |> Module.split() |> List.last() |> Macro.underscore()
    "#{resource_name}_#{action}"
  end

  defp record_lookup!(resource, %{type: type}, read_action) when type in [:update, :destroy] do
    lookup =
      if is_nil(read_action),
        do: Info.primary_action(resource, :read),
        else: Info.action(resource, read_action, :read)

    unless match?(%{public?: true}, lookup) and
             Enum.all?(lookup.arguments, &(&1.allow_nil? or not is_nil(&1.default))) do
      raise ArgumentError, "record lookup requires a public Ash read with no required inputs"
    end

    keys = Enum.map(Info.primary_key(resource), &Info.public_attribute(resource, &1))

    unless keys != [] and Enum.all?(keys, &match?(%{sensitive?: false}, &1)) do
      raise ArgumentError, "update and destroy tools require a public, non-sensitive primary key"
    end

    {keys, lookup.name}
  end

  defp record_lookup!(_, _, nil), do: {[], nil}

  defp record_lookup!(_, _, _),
    do: raise(ArgumentError, ":read_action applies to update and destroy tools")

  defp execute(
         %RunContext{deps: %{actor: actor, tenant: tenant}, idempotency_key: dispatch_key},
         args,
         resource,
         action,
         keys,
         read,
         domain
       ) do
    opts = [actor: actor, tenant: tenant, authorize?: true]
    opts = if domain, do: Keyword.put(opts, :domain, domain), else: opts

    action_opts =
      if is_binary(dispatch_key),
        do: Keyword.put(opts, :context, %{exagent: %{idempotency_key: dispatch_key}}),
        else: opts

    input = input(args, :input, %{})

    case keys do
      [] ->
        dispatch(resource, action, input, action_opts)

      [_ | _] ->
        key = input(args, :primary_key, %{})
        identity = Map.new(keys, &{&1.name, input(key, &1.name, nil)})

        case Ash.get(resource, identity, [action: read] ++ opts) do
          {:ok, %^resource{} = record} ->
            dispatch(record, action, input, action_opts)

          _ ->
            {:tool_error, "Ash could not find an authorized record for that primary key."}
        end
    end
  end

  defp execute(_, _, _, _, _, _, _), do: {:error, :ash_context_missing}

  # ExAgent validates JSON object keys without changing their original representation.
  defp input(args, field, default),
    do: Map.get(args, Atom.to_string(field), Map.get(args, field, default))

  defp dispatch(resource, %{type: :read} = action, input, opts) do
    query = Ash.Query.for_read(resource, action.name, input, opts)
    outcome = if action.get?, do: Ash.read_one(query, opts), else: Ash.read(query, opts)
    result(outcome, :read)
  end

  defp dispatch(target, %{type: type, name: name}, input, opts) do
    {subject, run} =
      case type do
        :create -> {Ash.Changeset.for_create(target, name, input, opts), &Ash.create/2}
        :update -> {Ash.Changeset.for_update(target, name, input, opts), &Ash.update/2}
        :destroy -> {Ash.Changeset.for_destroy(target, name, input, opts), &Ash.destroy/2}
        :action -> {Ash.ActionInput.for_action(target, name, input, opts), &Ash.run_action/2}
      end

    dispatch_write(subject, run, type, opts)
  end

  defp dispatch_write(%{valid?: false}, _run, _type, _opts),
    do: {:tool_error, "Ash rejected the action input. Check the arguments and try again."}

  defp dispatch_write(subject, run, type, opts) do
    # A handler can return a Forbidden error after doing work. Only a policy
    # refusal before dispatch tells us the handler did not run.
    case Ash.can(subject, opts[:actor], tenant: opts[:tenant]) do
      {:ok, decision} when decision in [true, :maybe] ->
        subject |> run.(opts) |> result(type)

      {:ok, false} ->
        {:tool_error, "Ash did not authorize this action."}

      {:error, %Ash.Error.Forbidden{}} ->
        {:tool_error, "Ash did not authorize this action."}

      {:error, _} ->
        {:tool_error, "Ash could not check authorization for this action."}
    end
  end

  defp result(:ok, :destroy), do: {:ok, %{"destroyed" => true}}
  defp result(:ok, :action), do: {:ok, nil}
  defp result({:ok, value}, _), do: encode(value)
  defp result({:error, _}, :read), do: {:tool_error, "The Ash read action failed."}
  defp result({:error, _}, _), do: {:unknown, :ash_action_failed}

  defp encode(value) do
    with {:ok, json} <- Jason.encode(project(value), maps: :strict),
         {:ok, result} <- Jason.decode(json) do
      {:ok, result}
    else
      {:error, _} -> projection_error()
    end
  rescue
    _ -> projection_error()
  end

  defp projection_error(),
    do: {:tool_error, "Ash completed the action but its result is not JSON."}

  defp project(%page{results: results, more?: more?})
       when page in [Ash.Page.Keyset, Ash.Page.Offset],
       do: %{"results" => project(results), "more" => more?}

  defp project(%module{} = value) do
    if Info.resource?(module) do
      for %{name: name, sensitive?: false} <- Info.public_attributes(module),
          {:ok, field} <- [Map.fetch(value, name)],
          not is_struct(field, Ash.NotLoaded) and not is_struct(field, Ash.ForbiddenField),
          into: %{},
          do: {Atom.to_string(name), project(field)}
    else
      value
    end
  end

  defp project(value) when is_map(value),
    do: Map.new(value, fn {key, field} -> {key, project(field)} end)

  defp project(value) when is_list(value), do: Enum.map(value, &project/1)
  defp project(value), do: value
end
