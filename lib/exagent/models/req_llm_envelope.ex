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

  def prepare!(definitions) do
    names = Enum.map(definitions, & &1.name)
    unless length(names) == length(Enum.uniq(names)), do: fail!(:duplicate_tool_names)

    Map.new(definitions, fn definition ->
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

      wire = %{
        "type" => "object",
        "properties" => %{"arguments" => nested},
        "required" => ["arguments"],
        "additionalProperties" => false
      }

      {definition.name, %{logical: logical, wire: wire}}
    end)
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
  @strict_types ~w(string integer number boolean null)

  def strict?(%{"type" => "object"} = wire) do
    strict_node(wire, 0, %{properties: 5_000, enums: 1_000, characters: 120_000})
    true
  catch
    :non_strict_schema -> false
  end

  def strict?(_), do: false

  defp strict_node(%{"type" => "object", "properties" => properties} = schema, depth, budget)
       when is_map(properties) do
    qualify!(
      depth < 10 and only?(schema, @strict_object) and
        Enum.sort(Map.get(schema, "required", [])) == Enum.sort(Map.keys(properties)) and
        schema["additionalProperties"] === false
    )

    budget = spend(budget, :properties, map_size(properties))

    Enum.reduce(properties, budget, fn {name, sub}, budget ->
      strict_node(sub, depth + 1, spend(budget, :characters, characters(name)))
    end)
  end

  defp strict_node(%{"type" => "array", "items" => items} = schema, depth, budget) do
    qualify!(depth < 10 and only?(schema, @strict_array))
    strict_node(items, depth + 1, budget)
  end

  defp strict_node(%{"anyOf" => [_ | _] = variants} = schema, depth, budget) do
    qualify!(depth < 10 and only?(schema, ~w(anyOf description title)))
    Enum.reduce(variants, budget, &strict_node(&1, depth + 1, &2))
  end

  defp strict_node(%{"type" => type} = schema, _depth, budget) do
    types = List.wrap(type)

    qualify!(
      only?(schema, @strict_scalar) and types != [] and Enum.all?(types, &(&1 in @strict_types))
    )

    enum_budget(Map.get(schema, "enum", []), budget)
  end

  defp strict_node(%{"enum" => [_ | _] = values} = schema, _depth, budget) do
    qualify!(only?(schema, ~w(enum description title)))
    enum_budget(values, budget)
  end

  defp strict_node(_, _, _), do: throw(:non_strict_schema)

  defp enum_budget(values, budget) do
    n = length(values)
    budget = spend(budget, :enums, n)

    count =
      Enum.reduce(values, 0, fn
        s, acc when is_binary(s) -> acc + characters(s)
        v, acc when is_number(v) or is_boolean(v) or is_nil(v) -> acc
        _, _ -> throw(:non_strict_schema)
      end)

    qualify!(n <= 250 or count <= 15_000)
    spend(budget, :characters, count)
  end

  defp characters(s), do: characters(s, 0)
  defp characters(<<_::utf8, rest::binary>>, n), do: characters(rest, n + 1)
  defp characters(<<>>, n), do: n

  defp spend(budget, key, amount) do
    left = Map.fetch!(budget, key) - amount
    qualify!(left >= 0)
    Map.put(budget, key, left)
  end

  defp qualify!(true), do: :ok
  defp qualify!(false), do: throw(:non_strict_schema)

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
