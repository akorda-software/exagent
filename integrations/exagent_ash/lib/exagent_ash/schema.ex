defmodule ExAgentAsh.Schema do
  @moduledoc false

  alias Ash.Resource.Info
  alias Ash.Type

  def for_action(resource, action, keys) do
    fields =
      resource
      |> attribute_fields(action)
      |> Map.merge(argument_fields(action))

    {properties, required} =
      if map_size(fields) > 0 do
        input = object(Map.values(fields))
        {%{"input" => input}, if(input["required"] == [], do: [], else: ["input"])}
      else
        {%{}, []}
      end

    {properties, required} =
      case keys do
        [] ->
          {properties, required}

        [_ | _] ->
          primary_key = object(Enum.map(keys, &{&1, true, false}))
          {Map.put(properties, "primary_key", primary_key), ["primary_key" | required]}
      end

    object(properties, required)
  end

  defp attribute_fields(resource, %{type: type} = action)
       when type in [:create, :update, :destroy] do
    for field <- Info.public_attributes(resource),
        field.writable? and field.name in (action.accept || []),
        into: %{} do
      nullable? = field.allow_nil? or field.name in action.allow_nil_input

      required? =
        type == :create and
          (field.name in action.require_attributes or (not nullable? and is_nil(field.default)))

      {field.name, {field, required?, nullable?}}
    end
  end

  defp attribute_fields(_, _), do: %{}

  defp argument_fields(action) do
    for arg <- action.arguments, arg.public?, into: %{} do
      {arg.name, {arg, not arg.allow_nil? and is_nil(arg.default), arg.allow_nil?}}
    end
  end

  defp object(fields) do
    properties =
      Map.new(fields, fn {field, _required?, allows_nil?} ->
        property = field.type |> type(field.constraints) |> nullable(allows_nil?)

        property =
          if field.description,
            do: Map.put(property, "description", field.description),
            else: property

        {Atom.to_string(field.name), property}
      end)

    required = for {field, true, _} <- fields, do: Atom.to_string(field.name)
    object(properties, required)
  end

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(required),
      "additionalProperties" => false
    }
  end

  defp type({:array, item}, opts) do
    items = item |> type(opts[:items] || []) |> nullable(opts[:nil_items?])

    limits(%{"type" => "array", "items" => items}, opts,
      min_length: "minItems",
      max_length: "maxItems"
    )
  end

  defp type(type, opts) do
    module = Type.get_type(type)

    cond do
      Type.NewType.new_type?(module) ->
        type(Type.NewType.subtype_of(module), Type.NewType.constraints(module, opts))

      Spark.implements_behaviour?(module, Type.Enum) ->
        enum(module.values())

      true ->
        scalar(module, opts)
    end
  end

  defp scalar(Type.Atom, opts) when is_list(opts) do
    case opts[:one_of] do
      values when is_list(values) and values != [] -> enum(values)
      _ -> unsupported!(Type.Atom)
    end
  end

  defp scalar(type, opts) when type in [Type.String, Type.CiString] do
    schema = %{"type" => "string"}

    if (opts[:length_count] || Application.get_env(:ash, :default_string_length_count)) ==
         :codepoints do
      limits(schema, opts, min_length: "minLength", max_length: "maxLength")
    else
      schema
    end
  end

  defp scalar(Type.Integer, opts),
    do: limits(%{"type" => "integer"}, opts, min: "minimum", max: "maximum")

  defp scalar(Type.Float, opts),
    do: limits(%{"type" => "number"}, opts, min: "minimum", max: "maximum")

  defp scalar(Type.Decimal, _), do: %{"type" => ["number", "string"]}
  defp scalar(Type.Boolean, _), do: %{"type" => "boolean"}

  defp scalar(Type.Map, opts) do
    case opts[:fields] do
      nil ->
        %{"type" => "object"}

      fields ->
        object(
          Enum.map(fields, fn {name, spec} ->
            if spec[:init?] == false do
              raise ArgumentError, "Ash tool map fields must have initialized types"
            end

            nullable? = Keyword.get(spec, :allow_nil?, true)

            field = %{
              name: name,
              type: spec[:type],
              constraints: spec[:constraints] || [],
              description: spec[:description]
            }

            {field, not nullable?, nullable?}
          end)
        )
    end
  end

  defp scalar(type, _) when type in [Type.UUID, Type.UUIDv7],
    do: %{"type" => "string", "format" => "uuid"}

  defp scalar(Type.Date, _), do: %{"type" => "string", "format" => "date"}

  defp scalar(type, _) when type in [Type.UtcDatetime, Type.UtcDatetimeUsec],
    do: %{"type" => "string", "format" => "date-time"}

  defp scalar(type, _), do: unsupported!(type)

  defp limits(schema, opts, keys) do
    for {ash, json} <- keys, is_number(opts[ash]), into: schema, do: {json, opts[ash]}
  end

  defp enum(values), do: %{"type" => "string", "enum" => Enum.map(values, &to_string/1)}
  defp nullable(schema, true), do: %{"anyOf" => [schema, %{"type" => "null"}]}
  defp nullable(schema, _), do: schema

  defp unsupported!(type),
    do: raise(ArgumentError, "unsupported Ash tool input type #{inspect(type)}")
end
