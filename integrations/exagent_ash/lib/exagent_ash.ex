defmodule ExAgentAsh do
  @moduledoc stability: :candidate
  @moduledoc """
  Expose a selected Ash 3 action as an `ExAgent.Tool`.

  The host supplies `%{actor: actor, tenant: tenant}` in `RunContext.deps`.
  Use explicit `nil` values for anonymous actors or non-tenant resources.
  Ash authorization is enabled for the action and any record lookup.
  """

  alias Ash.Resource.Info
  alias ExAgent.{Options, RunContext, Tool}
  alias ExAgentAsh.Schema
  @label "ExAgentAsh.from_action"

  @doc """
  Build a tool for a public action. Raises `ArgumentError` for unsupported
  action definitions or option values.

  The schema exposes public action arguments and accepted public writable
  attributes under `"input"`. Update and destroy also require a
  `"primary_key"` object. The lookup uses the primary read action unless a
  different one is selected with `:read_action`.

  Options include `:name`, `:description`, `:requires_approval` and
  `:reconcile`. For a write, `:reconcile` accepts the read-only
  arity-one `ExAgent.Tool.reconciler/0` callback. Bind its actor and tenant from
  host-authorized scope. A dispatched C7 key is available in the action's
  context under `[:exagent, :idempotency_key]`.
  Read actions have `effect: :read`. All other actions have `effect: :write`.
  """
  @spec from_action(module(), atom(), keyword()) :: Tool.t()
  def from_action(resource, action_name, opts \\ []) do
    opts =
      Options.validate!(opts, @label, [
        :name,
        :description,
        :read_action,
        :reconcile,
        requires_approval: false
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

    Tool.new(
      name: name,
      description: description,
      requires_approval: opts[:requires_approval],
      parameters_json_schema: Schema.for_action(resource, action, keys),
      effect: if(action.type == :read, do: :read, else: :write),
      reconcile: reconcile,
      call: fn ctx, args -> execute(ctx, args, resource, action, keys, read_action) end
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
         read
       ) do
    opts = [actor: actor, tenant: tenant, authorize?: true]

    action_opts =
      if is_binary(dispatch_key),
        do: Keyword.put(opts, :context, %{exagent: %{idempotency_key: dispatch_key}}),
        else: opts

    input = input(args, :input, %{})

    case keys do
      [] ->
        resource
        |> dispatch(action, input, action_opts)
        |> result(action.type)

      [_ | _] ->
        key = input(args, :primary_key, %{})
        identity = Map.new(keys, &{&1.name, input(key, &1.name, nil)})

        case Ash.get(resource, identity, [action: read] ++ opts) do
          {:ok, %^resource{} = record} ->
            record |> dispatch(action, input, action_opts) |> result(action.type)

          _ ->
            {:tool_error, "Ash could not find an authorized record for that primary key."}
        end
    end
  end

  defp execute(_, _, _, _, _, _), do: {:error, :ash_context_missing}

  # ExAgent validates JSON object keys without changing their original representation.
  defp input(args, field, default),
    do: Map.get(args, Atom.to_string(field), Map.get(args, field, default))

  defp dispatch(resource, %{type: :read} = action, input, opts) do
    query = Ash.Query.for_read(resource, action.name, input, opts)
    if action.get?, do: Ash.read_one(query, opts), else: Ash.read(query, opts)
  end

  defp dispatch(resource, %{type: :create, name: name}, input, opts) do
    resource |> Ash.Changeset.for_create(name, input, opts) |> Ash.create(opts)
  end

  defp dispatch(record, %{type: :update, name: name}, input, opts) do
    record |> Ash.Changeset.for_update(name, input, opts) |> Ash.update(opts)
  end

  defp dispatch(record, %{type: :destroy, name: name}, input, opts) do
    record |> Ash.Changeset.for_destroy(name, input, opts) |> Ash.destroy(opts)
  end

  defp dispatch(resource, %{type: :action, name: name}, input, opts) do
    resource |> Ash.ActionInput.for_action(name, input, opts) |> Ash.run_action(opts)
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
