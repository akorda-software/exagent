defmodule ExAgent.OutputSchema.Compact do
  @moduledoc false

  alias ExAgent.Tool.JSON

  @render_version 1
  @identifier ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @primitive_types ~w(string integer number boolean null)
  @unsupported ~w($ref allOf oneOf if then else dependentSchemas patternProperties prefixItems
                  contains items additionalItems)
  @subschemas ~w(additionalProperties items anyOf not propertyNames allOf oneOf
                 if then else prefixItems contains additionalItems unevaluatedItems
                 unevaluatedProperties contentSchema)
  @named_subschemas ~w(properties patternProperties dependentSchemas $defs definitions dependencies)
  @bounds [
    {"minimum", ">= "},
    {"exclusiveMinimum", "> "},
    {"maximum", "<= "},
    {"exclusiveMaximum", "< "},
    {"multipleOf", "multipleOf: "},
    {"minLength", "minLength: "},
    {"maxLength", "maxLength: "},
    {"minItems", "minItems: "},
    {"maxItems", "maxItems: "}
  ]

  def render_version, do: @render_version

  def render_union(branches) do
    Enum.map_join(branches, " |\n", fn branch ->
      schema =
        if branch.description,
          do: Map.delete(branch.json_schema, "description"),
          else: branch.json_schema

      {text, _union?, notes} = node(schema, "  ")
      member = annotate("  " <> property_name(branch.name) <> ": " <> text <> ",", notes)
      open = annotate("{", words(branch.description))
      open <> "\n" <> member <> "\n}"
    end)
  end

  @spec render(term()) :: {String.t(), [String.t()]}
  def render(schema) do
    with {:ok, schema} <- JSON.normalize(schema) do
      {text, _union?, notes} = node(schema, "")
      {annotate(text, notes), schema |> lossy_paths("", []) |> Enum.sort()}
    else
      _ -> {"unknown", []}
    end
  end

  defp node(schema, indent) when is_map(schema) do
    if Enum.any?(@unsupported, &unsupported?(schema, &1)) do
      {"unknown", false, []}
    else
      {type, union?, inherited} = shape(schema, indent)
      {type, union?, Enum.uniq(notes(schema) ++ inherited)}
    end
  end

  defp node(_, _), do: {"unknown", false, []}

  defp unsupported?(schema, "items"), do: is_list(schema["items"])
  defp unsupported?(schema, keyword), do: Map.has_key?(schema, keyword)

  defp shape(%{"const" => value}, _), do: {Jason.encode!(value), false, []}

  defp shape(%{"enum" => [_ | _] = values}, _),
    do: values |> Enum.map(&{Jason.encode!(&1), false, []}) |> union()

  defp shape(%{"anyOf" => [_ | _] = variants}, indent) do
    members = Enum.map(variants, &node(&1, indent))
    nullable? = length(members) == 2 and Enum.any?(members, &match?({"null", _, _}, &1))

    if nullable? do
      union(members)
    else
      # A constraint on one alternative should not constrain the whole union.
      members
      |> Enum.with_index()
      |> Enum.map(fn {{type, union?, notes}, index} ->
        {type, union?, prefix_notes(notes, "anyOf[#{index}]: ")}
      end)
      |> union()
    end
  end

  defp shape(%{"type" => [_ | _] = types} = schema, indent) do
    types
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&shape(%{schema | "type" => &1}, indent))
    |> union()
  end

  defp shape(%{"type" => "array"} = schema, indent) do
    {child, union?, notes} = node(schema["items"], indent)
    type = if union?, do: "(" <> child <> ")[]", else: child <> "[]"
    {type, false, prefix_notes(notes, "items: ")}
  end

  defp shape(%{"type" => "object"} = schema, indent), do: object(schema, indent)
  defp shape(%{"type" => type}, _) when type in @primitive_types, do: {type, false, []}
  defp shape(_, _), do: {"unknown", false, []}

  defp union([]), do: {"unknown", false, []}

  defp union(members) do
    {nulls, others} = Enum.split_with(members, &match?({"null", _, _}, &1))
    members = others ++ nulls
    types = members |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    union? = length(types) > 1 or Enum.any?(members, &elem(&1, 1))
    {Enum.join(types, " | "), union?, Enum.flat_map(members, &elem(&1, 2))}
  end

  defp object(%{"properties" => properties} = schema, indent)
       when is_map(properties) and map_size(properties) > 0 do
    required =
      if is_list(schema["required"]), do: MapSet.new(schema["required"]), else: MapSet.new()

    property_indent = indent <> "  "

    fields =
      properties
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("\n", fn {key, property} ->
        name = property_name(key)
        optional = if MapSet.member?(required, key), do: "", else: "?"
        {type, _union?, notes} = node(property, property_indent)
        annotate(property_indent <> name <> optional <> ": " <> type <> ",", notes)
      end)

    notes =
      if is_map(schema["additionalProperties"]) do
        # Keep the named fields visible and describe the rule for the extra ones.
        {type, _, notes} = record(schema["additionalProperties"], indent)
        ["additionalProperties: " <> String.replace(type, ~r/\s+/u, " ") | notes]
      else
        []
      end

    {"{\n" <> fields <> "\n" <> indent <> "}", false, notes}
  end

  defp object(%{"additionalProperties" => false}, _indent), do: {"{}", false, []}
  defp object(schema, indent), do: record(schema["additionalProperties"], indent)

  defp record(schema, indent) do
    {child, _union?, notes} = node(schema, indent)
    {"Record<string, " <> child <> ">", false, prefix_notes(notes, "additionalProperties: ")}
  end

  defp notes(schema) do
    description = words(schema["description"])
    format = words(schema["format"])

    bounds =
      for {keyword, label} <- @bounds,
          value = schema[keyword],
          is_number(value),
          do: label <> Jason.encode!(value)

    exclusions =
      case schema["not"] do
        %{"enum" => [_ | _] = values} ->
          ["not: " <> Enum.map_join(values, " | ", &Jason.encode!/1)]

        _ ->
          []
      end

    pattern =
      if is_binary(schema["pattern"]),
        do: ["pattern: " <> Jason.encode!(schema["pattern"])],
        else: []

    description ++ prefix_notes(format, "format: ") ++ bounds ++ exclusions ++ pattern
  end

  defp words(text) when is_binary(text) do
    case text |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> []
      text -> [text]
    end
  end

  defp words(_), do: []

  defp prefix_notes(notes, prefix), do: Enum.map(notes, &(prefix <> &1))

  defp annotate(text, []), do: text
  defp annotate(text, notes), do: text <> " // " <> Enum.join(notes, ", ")

  defp property_name(key),
    do: if(Regex.match?(@identifier, key), do: key, else: Jason.encode!(key))

  # Walk schema positions only. A property name or a literal object in a
  # const/enum is data and may use the same spelling as a schema keyword.
  defp lossy_paths(schema, path, acc) when is_map(schema) do
    acc =
      Enum.reduce(@unsupported, acc, fn key, acc ->
        if unsupported?(schema, key), do: [JSON.pointer(path, key) | acc], else: acc
      end)

    acc =
      Enum.reduce(@subschemas, acc, fn key, acc ->
        lossy_paths(schema[key], JSON.pointer(path, key), acc)
      end)

    Enum.reduce(@named_subschemas, acc, fn key, acc ->
      case schema[key] do
        children when is_map(children) ->
          parent = JSON.pointer(path, key)

          Enum.reduce(children, acc, fn {name, child}, acc ->
            lossy_paths(child, JSON.pointer(parent, name), acc)
          end)

        _ ->
          acc
      end
    end)
  end

  defp lossy_paths(children, path, acc) when is_list(children) do
    children
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {child, index}, acc ->
      lossy_paths(child, JSON.pointer(path, Integer.to_string(index)), acc)
    end)
  end

  defp lossy_paths(_, _, acc), do: acc
end
