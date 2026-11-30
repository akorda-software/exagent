defmodule ExAgent.Models.ReqLLMEnvelope do
  @moduledoc false
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Tool

  @codec "exagent.arguments/1"
  @raw_codec "exagent.raw_arguments/1"
  @annotations ~w(title description default examples deprecated readOnly writeOnly)
  @values ~w(type enum const required minimum maximum exclusiveMinimum exclusiveMaximum multipleOf minLength maxLength pattern format minItems maxItems uniqueItems minContains maxContains minProperties maxProperties)
  @single ~w(additionalProperties items contains propertyNames not if then else)
  @lists ~w(anyOf allOf oneOf prefixItems)
  @maps ~w(properties patternProperties dependentSchemas)

  def codec, do: @codec
  def raw?(%ToolCall{metadata: %{"arguments_codec" => @raw_codec}}), do: true
  def raw?(_), do: false

  def schema!(schema) do
    schema = normalize!(schema)

    unless is_boolean(schema) or match?(%{"type" => "object"}, schema),
      do: fail!({:unsupported, :tool_schema_root})

    subset!(schema)
    prepare_tool!(Tool.new(name: "output", parameters_json_schema: schema))
    schema
  end

  def prepare!(definitions, function_projections \\ %{}) do
    names = Enum.map(definitions, & &1.name)
    unless length(names) == length(Enum.uniq(names)), do: fail!(:duplicate_tool_names)

    Map.new(definitions, fn definition ->
      case Map.fetch(function_projections, definition.name) do
        {:ok, wire} ->
          {definition.name, %{logical: prepare_tool!(definition), wire: wire}}

        :error ->
          {definition.name, prepare_definition!(definition)}
      end
    end)
  end

  defp prepare_definition!(definition) do
    # Tool.new/1 uses the unconstrained JSON schema by default. R1.2 already
    # requires an object in the arguments field, just as for boolean true.
    schema =
      case definition.parameters_json_schema do
        empty when empty == %{} -> true
        schema -> schema!(schema)
      end

    logical = Tool.new(name: definition.name, parameters_json_schema: schema)
    logical = prepare_tool!(logical)
    nested = if schema == true, do: %{"type" => "object"}, else: schema

    %{logical: logical, wire: wrap(nested)}
  end

  def wrap(schema) do
    %{
      "type" => "object",
      "properties" => %{"arguments" => schema},
      "required" => ["arguments"],
      "additionalProperties" => false
    }
  end

  # R1.2 validates the envelope on the public stock call. Duplicate keys can
  # only be observed if ReqLLM preserved the original arguments string. The
  # logical schema and tool name belong to the core, which validates them before
  # permissions and invocation and reports correctable errors to the model.
  def decode!(call) do
    metadata = ReqLLM.ToolCall.metadata(call)

    # Stock can attach an error to fallback arguments that otherwise look valid.
    if not is_map(metadata) or not is_nil(metadata[:error]) or not is_nil(metadata["error"]) or
         metadata[:invalid_arguments] not in [nil, false] or
         metadata["invalid_arguments"] not in [nil, false],
       do: fail!(:invalid_tool_arguments)

    with json when is_binary(json) <- call.function.arguments,
         {:ok, object} when is_map(object) <- Tool.JSON.decode_unique(json) do
      case object do
        %{"arguments" => args} when map_size(object) == 1 and is_map(args) -> {args, @codec}
        _ -> {object, @raw_codec}
      end
    else
      _ -> fail!(:invalid_tool_arguments)
    end
  end

  # History replays the received shape, including calls rejected by the gate.
  def encode!(call) do
    case call.metadata["arguments_codec"] do
      @codec -> Jason.encode!(%{"arguments" => history_object!(call.args)})
      @raw_codec -> Jason.encode!(history_object!(call.args))
      _ -> fail!({:unsupported, :tool_history_codec})
    end
  end

  defp history_object!(args) do
    case Tool.JSON.normalize(args) do
      {:ok, args} when is_map(args) -> args
      _ -> fail!(:invalid_tool_history)
    end
  end

  # OpenAI strict mode constrains a call to its schema, but stock 1.31 first marks
  # every property required and closes every object. A wire schema qualifies only
  # where that rewrite preserves the schema: every object lists all its properties as
  # required and allows no others, and every keyword is one whose strict meaning
  # was checked against the API. Anything else keeps `strict: false`.
  @strict_object ~w(type properties required additionalProperties description title)
  @strict_array ~w(type items minItems maxItems description title)
  @strict_scalar ~w(type enum description title minimum maximum exclusiveMinimum exclusiveMaximum pattern)
  @strict_union ~w(anyOf description title)
  @strict_enum ~w(enum description title)
  @strict_types ~w(string integer number boolean null)

  def strict_keywords(:object), do: @strict_object
  def strict_keywords(:array), do: @strict_array
  def strict_keywords(:scalar), do: @strict_scalar
  def strict_keywords(:union), do: @strict_union
  def strict_keywords(:enum), do: @strict_enum

  def strict?(wire), do: strict_result(wire) == :ok

  def check_strict(wire) do
    case strict_result(wire) do
      :ok ->
        :ok

      {:error, path, reason} ->
        pointer = Enum.reduce(Enum.reverse(path), "", &Tool.JSON.pointer(&2, &1))
        {:error, {pointer, reason}}
    end
  end

  defp strict_result(%{"type" => "object"} = wire) do
    strict_node(wire, 0, %{properties: 5_000, enums: 1_000, characters: 120_000}, [])
    :ok
  catch
    {:non_strict_schema, path, reason} -> {:error, path, reason}
  end

  defp strict_result(_), do: {:error, [], :object_root_required}

  defp strict_node(
         %{"type" => "object", "properties" => properties} = schema,
         depth,
         budget,
         path
       )
       when is_map(properties) do
    qualify!(depth < 10, path, :depth_limit)

    qualify!(
      only?(schema, @strict_object) and
        Enum.sort(Map.get(schema, "required", [])) == Enum.sort(Map.keys(properties)) and
        schema["additionalProperties"] === false,
      path,
      :object_schema
    )

    budget = spend(budget, :properties, map_size(properties), path)

    Enum.reduce(properties, budget, fn {name, sub}, budget ->
      child = [name | path]
      strict_node(sub, depth + 1, spend(budget, :characters, characters(name), child), child)
    end)
  end

  defp strict_node(%{"type" => "array", "items" => items} = schema, depth, budget, path) do
    qualify!(depth < 10, path, :depth_limit)
    qualify!(only?(schema, @strict_array), path, :array_schema)
    strict_node(items, depth + 1, budget, ["items" | path])
  end

  defp strict_node(%{"anyOf" => [_ | _] = variants} = schema, depth, budget, path) do
    qualify!(depth < 10, path, :depth_limit)
    qualify!(only?(schema, @strict_union), path, :any_of_schema)

    Enum.reduce(Enum.with_index(variants), budget, fn {variant, index}, budget ->
      strict_node(variant, depth + 1, budget, [Integer.to_string(index), "anyOf" | path])
    end)
  end

  defp strict_node(%{"type" => type} = schema, _depth, budget, path) do
    types = List.wrap(type)

    qualify!(
      only?(schema, @strict_scalar) and types != [] and Enum.all?(types, &(&1 in @strict_types)),
      path,
      :scalar_schema
    )

    enum_budget(Map.get(schema, "enum", []), budget, path)
  end

  defp strict_node(%{"enum" => [_ | _] = values} = schema, _depth, budget, path) do
    qualify!(only?(schema, @strict_enum), path, :enum_schema)
    enum_budget(values, budget, path)
  end

  defp strict_node(_, _, _, path), do: throw({:non_strict_schema, path, :schema_shape})

  defp enum_budget(values, budget, path) when is_list(values) do
    n = length(values)
    budget = spend(budget, :enums, n, path)

    count =
      Enum.reduce(values, 0, fn
        s, acc when is_binary(s) -> acc + characters(s)
        v, acc when is_number(v) or is_boolean(v) or is_nil(v) -> acc
        _, _ -> throw({:non_strict_schema, path, :enum_schema})
      end)

    qualify!(n <= 250 or count <= 15_000, path, :enum_character_limit)
    spend(budget, :characters, count, path)
  end

  defp enum_budget(_, _, path), do: throw({:non_strict_schema, path, :enum_schema})

  defp characters(s), do: characters(s, 0)
  defp characters(<<_::utf8, rest::binary>>, n), do: characters(rest, n + 1)
  defp characters(<<>>, n), do: n

  defp spend(budget, key, amount, path) do
    left = Map.fetch!(budget, key) - amount
    qualify!(left >= 0, path, {:schema_budget, key})
    Map.put(budget, key, left)
  end

  defp qualify!(true, _, _), do: :ok
  defp qualify!(false, path, reason), do: throw({:non_strict_schema, path, reason})

  defp only?(schema, keys), do: Enum.all?(Map.keys(schema), &(&1 in keys))

  defp prepare_tool!(tool) do
    case Tool.prepare(tool) do
      {:ok, prepared} -> prepared
      _ -> fail!(:invalid_tool_schema)
    end
  end

  defp normalize!(schema) do
    case Tool.JSON.normalize(schema) do
      {:ok, normal} -> normal
      _ -> fail!(:invalid_tool_schema)
    end
  end

  defp subset!(schema) when is_boolean(schema), do: :ok

  defp subset!(schema) when is_map(schema) do
    Enum.each(schema, fn {key, value} ->
      cond do
        key in @annotations or key in @values -> :ok
        key in @single -> subset!(value)
        key in @lists and is_list(value) -> Enum.each(value, &subset!/1)
        key in @maps and is_map(value) -> Enum.each(Map.values(value), &subset!/1)
        true -> fail!({:unsupported, :tool_schema_keyword})
      end
    end)
  end

  defp subset!(_), do: fail!(:invalid_tool_schema)
  defp fail!(reason), do: throw({:req_llm_adapter, reason})
end
