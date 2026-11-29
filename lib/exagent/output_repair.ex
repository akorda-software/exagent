defmodule ExAgent.OutputRepair do
  @moduledoc false

  alias ExAgent.OutputRepair.Scanner
  alias ExAgent.Tool.JSON

  @repair_version 1
  @kind_order [
    :bom,
    :leading_think_block,
    :markdown_fence,
    :surrounding_text,
    :comments,
    :trailing_comma,
    :unescaped_control_chars,
    :unescaped_quotes,
    :field_alias,
    :string_to_integer,
    :string_to_number,
    :string_to_boolean,
    :single_to_array,
    :enum_normalization
  ]
  @unsupported ~w($ref allOf oneOf if then else dependentSchemas patternProperties prefixItems contains)
  @integer ~r/\A-?(?:0|[1-9][0-9]*)\z/
  @number ~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/

  def repair_version, do: @repair_version

  def preview_prefix(raw), do: Scanner.preview_prefix(raw)

  # Select the output after decoding the whole object. A prompted union binds
  # the selected branch to the sole outer key before any schema alignment.
  def repair(source, select) when is_function(select, 1) do
    with {:ok, decoded, kinds, pointers} <- decode(source),
         {:ok, data, branch} <- select.(decoded),
         {:ok, schema} <- JSON.normalize(branch.json_schema) do
      aliases = Map.get(branch, :aliases, %{})
      pointers = if name = Map.get(branch, :name), do: pointers && pointers[name], else: pointers

      with :ok <- validate_quotes(pointers, schema, aliases),
           {:ok, data, receipt} <- align_object(data, schema, aliases, kinds) do
        {:ok, data, branch, receipt}
      end
    else
      _ -> :error
    end
  end

  def repair(source, schema) do
    with {:ok, data, _, receipt} <- repair(source, &{:ok, &1, %{json_schema: schema}}),
         do: {:ok, data, receipt}
  end

  def align_decoded(data, schema, aliases) do
    with {:ok, data} when is_map(data) <- JSON.normalize(data),
         {:ok, schema} <- JSON.normalize(schema) do
      align_object(data, schema, aliases, %{})
    else
      _ -> :error
    end
  end

  defp align_object(data, schema, aliases, kinds) do
    with {:ok, data, kinds} <- align_aliases(data, aliases, kinds) do
      {data, kinds} = align(data, schema, kinds)

      {:ok, data,
       %{
         kinds: Enum.filter(@kind_order, &Map.has_key?(kinds, &1)),
         repair_version: @repair_version
       }}
    end
  end

  defp decode({:text, raw}), do: Scanner.decode(raw)
  defp decode({:ok, data}) when is_map(data), do: {:ok, data, %{}, nil}
  defp decode(_), do: :error

  def alias_present?(data, %{fields: fields, embeds: embeds}) when is_map(data) do
    Enum.any?(data, fn {key, value} ->
      key = if is_atom(key), do: Atom.to_string(key), else: key
      Map.has_key?(fields, key) or alias_present?(value, embeds[key])
    end)
  end

  def alias_present?(values, %{fields: _} = aliases) when is_list(values),
    do: Enum.any?(values, &alias_present?(&1, aliases))

  def alias_present?(_value, _aliases), do: false

  defp align_aliases(data, %{fields: fields, embeds: embeds}, kinds) when is_map(data) do
    Enum.reduce_while(data, {:ok, %{}, kinds}, fn {key, value}, {:ok, attrs, kinds} ->
      canonical = Map.get(fields, key, key)

      with false <- Map.has_key?(attrs, canonical),
           {:ok, value, kinds} <- align_aliases(value, embeds[canonical], kinds) do
        kinds = if key == canonical, do: kinds, else: Map.put(kinds, :field_alias, true)
        {:cont, {:ok, Map.put(attrs, canonical, value), kinds}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp align_aliases(values, %{fields: _} = aliases, kinds) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, [], kinds}, fn value, {:ok, items, kinds} ->
      case align_aliases(value, aliases, kinds) do
        {:ok, value, kinds} -> {:cont, {:ok, [value | items], kinds}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items, kinds} -> {:ok, Enum.reverse(items), kinds}
      :error -> :error
    end
  end

  defp align_aliases(value, _aliases, kinds), do: {:ok, value, kinds}

  # Every repaired quote span must identify a string property in the schema
  # of the selected branch. Resolve an exact alias to its canonical name
  # when checking that property's type.
  defp validate_quotes(nil, _schema, _aliases), do: :ok

  defp validate_quotes(pointers, schema, aliases) when is_map(schema) and is_map(pointers) do
    schema = non_null_schema(schema)

    valid? =
      Enum.all?(pointers, fn
        {key, path} when is_binary(key) ->
          canonical = get_in(aliases, [:fields, key]) || key
          property = get_in(schema, ["properties", canonical])
          validate_quotes(path, property, get_in(aliases, [:embeds, canonical])) == :ok

        {index, path} when is_integer(index) and is_map(path) ->
          validate_quotes(path, schema["items"], aliases) == :ok

        _ ->
          false
      end)

    if valid?, do: :ok, else: :error
  end

  defp validate_quotes(:repaired, schema, _) when is_map(schema) do
    if non_null_schema(schema)["type"] == "string", do: :ok, else: :error
  end

  defp validate_quotes(_, _, _), do: :error

  defp non_null_schema(%{"anyOf" => choices} = schema) do
    case nullable_schema(choices) do
      {:ok, inner} when is_map(inner) -> non_null_schema(inner)
      _ -> schema
    end
  end

  defp non_null_schema(%{"type" => types} = schema) do
    case nullable(types, "null") do
      {:ok, inner} -> %{schema | "type" => inner}
      :error -> schema
    end
  end

  defp non_null_schema(schema), do: schema

  defp align(value, schema, kinds) when is_map(schema) do
    if Enum.any?(@unsupported, &Map.has_key?(schema, &1)) or
         is_map(schema["additionalProperties"]) do
      {value, kinds}
    else
      align_node(value, schema, kinds)
    end
  end

  defp align(value, _schema, kinds), do: {value, kinds}

  defp align_node(value, %{"anyOf" => choices} = schema, kinds) do
    case nullable_schema(choices) do
      {:ok, inner} ->
        {value, kinds} = align(value, inner, kinds)
        align_enum(value, schema["enum"], kinds)

      :error ->
        {value, kinds}
    end
  end

  defp align_node(nil, _schema, kinds), do: {nil, kinds}

  defp align_node(value, schema, kinds) do
    type =
      case nullable(schema["type"], "null") do
        {:ok, inner} -> inner
        :error -> schema["type"]
      end

    {value, kinds} = align_type(value, type, schema, kinds)
    align_enum(value, schema["enum"], kinds)
  end

  defp nullable([inner, null], null), do: {:ok, inner}
  defp nullable([null, inner], null), do: {:ok, inner}
  defp nullable(_, _), do: :error

  defp nullable_schema([inner, %{"type" => "null"}]), do: {:ok, inner}
  defp nullable_schema([%{"type" => "null"}, inner]), do: {:ok, inner}
  defp nullable_schema(_), do: :error

  defp align_type(value, "integer", _schema, kinds) when is_binary(value) do
    if Regex.match?(@integer, value),
      do: {String.to_integer(value), Map.put(kinds, :string_to_integer, true)},
      else: {value, kinds}
  end

  defp align_type(value, "number", _schema, kinds) when is_binary(value) do
    with true <- Regex.match?(@number, value),
         {:ok, number} when is_number(number) <- JSON.decode_unique(value) do
      {number, Map.put(kinds, :string_to_number, true)}
    else
      _ -> {value, kinds}
    end
  end

  defp align_type(value, "boolean", _schema, kinds) when is_binary(value) do
    case enum_key(value) do
      "true" -> {true, Map.put(kinds, :string_to_boolean, true)}
      "false" -> {false, Map.put(kinds, :string_to_boolean, true)}
      _ -> {value, kinds}
    end
  end

  defp align_type(values, "array", schema, kinds) when is_list(values),
    do: Enum.map_reduce(values, kinds, &align(&1, schema["items"], &2))

  defp align_type(value, "array", schema, kinds) do
    {value, kinds} = align(value, schema["items"], Map.put(kinds, :single_to_array, true))
    {[value], kinds}
  end

  defp align_type(values, "object", %{"properties" => properties}, kinds)
       when is_map(values) and is_map(properties) do
    Enum.reduce(values, {%{}, kinds}, fn {key, value}, {acc, kinds} ->
      {value, kinds} = align(value, properties[key], kinds)
      {Map.put(acc, key, value), kinds}
    end)
  end

  defp align_type(value, _type, _schema, kinds), do: {value, kinds}

  defp align_enum(value, choices, kinds) when is_binary(value) and is_list(choices) do
    if value in choices do
      {value, kinds}
    else
      normalized = enum_key(value)

      matches =
        for choice <- choices, is_binary(choice) and enum_key(choice) == normalized, do: choice

      case matches do
        [choice] -> {choice, Map.put(kinds, :enum_normalization, true)}
        _ -> {value, kinds}
      end
    end
  end

  defp align_enum(value, _choices, kinds), do: {value, kinds}
  defp enum_key(value), do: value |> String.trim() |> String.downcase(:ascii)
end
