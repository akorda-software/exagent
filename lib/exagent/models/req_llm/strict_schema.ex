defmodule ExAgent.Models.ReqLLM.StrictSchema do
  @moduledoc false

  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Tool.{JSON, Validator}

  @unsupported ~w(patternProperties oneOf allOf prefixItems $ref $dynamicRef $recursiveRef)
  @schema_keywords ~w(items contains propertyNames not if then else additionalItems unevaluatedProperties unevaluatedItems)
  @schema_maps ~w(properties $defs definitions dependentSchemas dependencies)

  def openai(%{output_mode: :native, output_object: object}) do
    case project(object.json_schema, Map.get(object, :module), :native) do
      {:error, {path, reason}} -> {:error, "#{path}: #{reason}"}
      ok -> ok
    end
  end

  def openai(%{output_mode: :tool, output_tools: tools} = params) do
    modules = Map.get(params, :output_tool_modules, %{})

    case project_tools(tools, modules) do
      {:error, {name, path, reason}} -> {:error, "#{name} #{path}: #{reason}"}
      ok -> ok
    end
  end

  def function_tools(tools), do: project_tools(tools, %{})

  defp project_tools(tools, modules) do
    Enum.reduce_while(tools, {:ok, %{}}, fn tool, {:ok, schemas} ->
      case project(tool.parameters_json_schema, modules[tool.name], :tool) do
        {:ok, schema} -> {:cont, {:ok, Map.put(schemas, tool.name, schema)}}
        {:error, {path, reason}} -> {:halt, {:error, {tool.name, path, reason}}}
      end
    end)
  end

  defp project(schema, module, mode) do
    with {:ok, %{"type" => "object"} = schema} <- JSON.normalize(schema) do
      check_keywords!(schema, "")
      source = if module, do: {:embed, module}
      projected = node(schema, source, "")
      wire = if mode == :tool, do: Envelope.wrap(projected), else: projected

      if Envelope.strict?(wire) do
        {:ok, wire}
      else
        {:error, {path, reason}} = Envelope.check_strict(wire)
        invalid!(path, inspect(reason))
      end
    else
      _ -> invalid!("", "expected a JSON object schema")
    end
  catch
    {:strict_schema, path, reason} -> {:error, {path, reason}}
  end

  # Local-only constraints also contain schema nodes. Check those before
  # taking the wire subset, while keeping literals such as enum values opaque.
  defp check_keywords!(schema, path) when is_map(schema) do
    case Enum.find(@unsupported, &Map.has_key?(schema, &1)) do
      nil -> :ok
      keyword -> invalid!(path, "#{keyword} is unsupported")
    end

    if is_list(schema["items"]), do: invalid!(path, "tuple items are unsupported")

    if Map.get(schema, "additionalProperties", false) !== false do
      invalid!(path, "additionalProperties must be false when declared")
    end

    Enum.each(schema, fn
      {key, child} when key in @schema_keywords ->
        check_keywords!(child, JSON.pointer(path, key))

      {key, children} when key in @schema_maps and is_map(children) ->
        parent = JSON.pointer(path, key)

        Enum.each(children, fn {name, child} ->
          check_keywords!(child, JSON.pointer(parent, name))
        end)

      {"anyOf", variants} when is_list(variants) ->
        parent = JSON.pointer(path, "anyOf")

        variants
        |> Enum.with_index()
        |> Enum.each(fn {child, index} ->
          check_keywords!(child, JSON.pointer(parent, Integer.to_string(index)))
        end)

      _ ->
        :ok
    end)
  end

  defp check_keywords!(_, _), do: :ok

  defp node(schema, source, path) when is_map(schema), do: shape(schema, source, path)
  defp node(_, _, path), do: invalid!(path, "expected a typed schema")

  defp shape(%{"anyOf" => [_ | _] = variants} = schema, source, path) do
    if Map.has_key?(schema, "type") or Map.has_key?(schema, "enum") do
      invalid!(path, "anyOf cannot be combined with type or enum")
    end

    branches =
      Enum.with_index(variants, fn variant, index ->
        node(variant, source, JSON.pointer(JSON.pointer(path, "anyOf"), Integer.to_string(index)))
      end)

    schema |> keep(:union) |> Map.put("anyOf", branches)
  end

  defp shape(%{"type" => "object"} = schema, source, path) do
    if map_type?(source) do
      invalid!(path, "Ecto map fields allow arbitrary keys through additionalProperties")
    end

    unless Map.has_key?(schema, "properties") or schema["additionalProperties"] == false do
      invalid!(path, "object must declare properties or set additionalProperties to false")
    end

    properties = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])

    unless is_map(properties) and is_list(required) and not List.improper?(required) do
      invalid!(path, "expected object properties and a required list")
    end

    if Enum.any?(required, &(not Map.has_key?(properties, &1))) do
      invalid!(path, "required properties must be declared")
    end

    required = MapSet.new(required)
    fields = ecto_fields(source)

    projected =
      Map.new(properties, fn {name, property} ->
        field = fields[name]
        field_path = JSON.pointer(path, name)
        value = node(property, field, field_path)

        unless MapSet.member?(required, name) or nullable?(property) or embeds_many?(field) do
          invalid!(field_path, "optional properties must accept null")
        end

        {name, value}
      end)

    schema
    |> keep(:object)
    |> Map.merge(%{
      "properties" => projected,
      "required" => Map.keys(projected),
      "additionalProperties" => false
    })
  end

  defp shape(%{"type" => "array"} = schema, source, path) do
    item_source = if match?({:array, _}, source), do: elem(source, 1)
    items = node(schema["items"], item_source, JSON.pointer(path, "items"))
    schema |> keep(:array) |> Map.put("items", items)
  end

  defp shape(%{"type" => types} = schema, source, path) when is_list(types) do
    # The strict subset represents nullable containers as branches.
    case Enum.reject(types, &(&1 == "null")) do
      [container] when container in ["array", "object"] and length(types) == 2 ->
        variant = schema |> Map.drop(~w(title description)) |> Map.put("type", container)

        schema
        |> Map.take(~w(title description))
        |> Map.put("anyOf", [variant, %{"type" => "null"}])
        |> shape(source, path)

      _ ->
        keep(schema, :scalar)
    end
  end

  defp shape(%{"type" => _} = schema, _, _), do: keep(schema, :scalar)
  defp shape(%{"enum" => _} = schema, _, _), do: keep(schema, :enum)
  defp shape(_, _, path), do: invalid!(path, "expected a supported type, enum or anyOf")

  defp keep(schema, shape), do: Map.take(schema, Envelope.strict_keywords(shape))

  defp nullable?(schema) when is_map(schema) do
    nullable_enum? = nil in List.wrap(schema["enum"])

    nullable_type? =
      case schema do
        %{"type" => type} -> "null" in List.wrap(type)
        %{"anyOf" => variants} -> Enum.any?(List.wrap(variants), &nullable?/1)
        _ -> nullable_enum?
      end

    nullable_type? and (not Map.has_key?(schema, "enum") or nullable_enum?) and
      is_nil(schema["const"]) and null_allowed?(schema)
  end

  defp nullable?(_), do: false

  defp null_allowed?(schema) when is_map_key(schema, "not") or is_map_key(schema, "if") do
    case Validator.prepare(schema) do
      {:ok, validator} -> match?({:ok, nil}, Validator.validate(nil, validator))
      {:error, _} -> false
    end
  end

  defp null_allowed?(_), do: true

  defp ecto_fields({:embed, module}) do
    Map.new(module.__schema__(:fields) ++ module.__schema__(:virtual_fields), fn field ->
      source =
        case module.__schema__(:embed, field) do
          %{cardinality: :many, related: child} -> {:array, {:embed, child}}
          %{cardinality: :one, related: child} -> {:embed, child}
          nil -> module.__schema__(:type, field) || module.__schema__(:virtual_type, field)
        end

      {Atom.to_string(field), source}
    end)
  end

  defp ecto_fields(_), do: %{}

  defp embeds_many?({:array, {:embed, _}}), do: true
  defp embeds_many?(_), do: false

  defp map_type?(:map), do: true
  defp map_type?({:map, _}), do: true
  defp map_type?(_), do: false

  @spec invalid!(String.t(), String.t()) :: no_return()
  defp invalid!(path, reason) do
    path = if path == "", do: "/", else: path
    throw({:strict_schema, path, reason})
  end
end
