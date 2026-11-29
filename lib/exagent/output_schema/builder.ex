defmodule ExAgent.OutputSchema.Builder do
  @moduledoc stability: :candidate
  @moduledoc """
  Builds object JSON Schemas at runtime. Each edit returns a new builder.

  To start from an Ecto schema, pass its advertised schema explicitly with
  `ExAgent.OutputSchema.json_schema(MySchema) |> Builder.from_schema()`.
  An agent using the built schema returns a JSON map and validates it with JSV.
  Ecto changeset validation applies when the agent uses the Ecto module itself
  as the output definition.

  For a durable run, reconstruct exactly the same built schema when resuming
  so its output fingerprint matches the checkpoint.

  **Stability — Candidate.**
  """

  alias ExAgent.Options
  alias ExAgent.OutputSchema.Adapter
  alias ExAgent.Tool.{JSON, Validator}

  @types ~w(string integer number boolean array object)a
  @field_options ~w(required nullable description enum format minimum maximum
                    min_length max_length min_items max_items pattern not_enum)a
  @null %{"type" => "null"}

  @enforce_keys [:schema]
  defstruct [:schema]

  @opaque t :: %__MODULE__{schema: map()}
  @type name :: atom() | String.t()
  @type field_path :: name() | [name()]
  @type field_schema ::
          :string
          | :integer
          | :number
          | :boolean
          | :array
          | :object
          | {:array, field_schema()}
          | map()
  @type scalar :: String.t() | number() | boolean() | nil

  @doc "Start an empty object schema."
  @spec new() :: t()
  def new, do: %__MODULE__{schema: %{"type" => "object", "properties" => %{}, "required" => []}}

  @doc "Start from a valid object JSON Schema map."
  @spec from_schema(map()) :: t()
  def from_schema(schema), do: %__MODULE__{schema: require_schema!(validate(schema))}

  @doc """
  Add or replace a field. Types can be primitive atoms, `{:array, item}`,
  or a JSON Schema map.

  `:required` defaults to false. `:nullable` defaults to true for optional fields
  and adds a null alternative to the supplied schema. Field options also include
  `:description`, `:enum`, `:not_enum`, `:format`, `:pattern`, `:minimum`,
  `:maximum`, `:min_length`, `:max_length`, `:min_items` and `:max_items`.
  Enum values must match the declared field type. A nullable field permits `nil`.
  """
  @spec put_field(t(), name(), field_schema(), keyword()) :: t()
  def put_field(%__MODULE__{schema: schema} = builder, name, type_or_schema, opts \\ []) do
    name = name!(name)
    opts = Options.validate!(opts, "OutputSchema.Builder.put_field", @field_options)
    required = boolean_option!(opts, :required, false)
    nullable = boolean_option!(opts, :nullable, not required)

    field = type_schema!(type_or_schema)
    field = if nullable and not nullable?(field), do: %{"anyOf" => [field, @null]}, else: field

    constraints =
      Map.new(Keyword.drop(opts, [:required, :nullable, :description]), &constraint!(&1, field))

    field = update_nullable(field, &Map.merge(object_form(&1), constraints))

    field =
      if Keyword.has_key?(opts, :description),
        do: describe(field, opts[:description]),
        else: field

    schema =
      schema
      |> Map.update("properties", %{name => field}, &Map.put(&1, name, field))
      |> Map.update(
        "required",
        if(required, do: [name], else: []),
        &mark_required(&1, name, required)
      )

    %{builder | schema: schema}
  end

  @doc "Remove an existing field and its required entry."
  @spec drop_field(t(), name()) :: t()
  def drop_field(%__MODULE__{schema: schema} = builder, name) do
    name = name!(name)

    unless Map.has_key?(Map.get(schema, "properties", %{}), name),
      do: missing_field!([name])

    schema =
      schema
      |> Map.update!("properties", &Map.delete(&1, name))
      |> Map.update("required", [], &List.delete(&1, name))

    %{builder | schema: schema}
  end

  @doc """
  Replace a field's enum. A path such as `[:lines, :category]` walks into array
  items and nullable objects to reach the named field. Values must match the
  field's declared type.
  """
  @spec put_enum(t(), field_path(), [scalar()]) :: t()
  def put_enum(builder, path, values) do
    edit_field(builder, path, &edit_enum(&1, values, fn _current, new -> new end))
  end

  @doc "Append values of the field's declared type, keeping the first occurrence of each JSON value."
  @spec add_enum_values(t(), field_path(), [scalar()]) :: t()
  def add_enum_values(builder, path, values) do
    edit_field(
      builder,
      path,
      &edit_enum(&1, values, fn current, new -> unique(current ++ new) end)
    )
  end

  @doc "Set a field description, including on the outer schema of a nullable field."
  @spec put_description(t(), field_path(), String.t()) :: t()
  def put_description(builder, path, text), do: edit_field(builder, path, &describe(&1, text))

  @doc "Return the normalized schema after checking its size and preparing it with JSV."
  @spec build(t()) :: {:ok, map()} | {:error, [map()]}
  def build(%__MODULE__{schema: schema}), do: validate(schema)

  @doc "Return the built schema or raise `ArgumentError` with the schema diagnostic."
  @spec build!(t()) :: map()
  def build!(builder), do: builder |> build() |> require_schema!()

  defp validate(schema) do
    with {:ok, schema} <- Adapter.normalize_json_schema(schema),
         {:ok, _} <- Validator.prepare(schema),
         do: {:ok, schema}
  end

  defp require_schema!({:ok, schema}), do: schema

  defp require_schema!({:error, [%{message: message, path: path} | _]}),
    do:
      raise(ArgumentError, "invalid OutputSchema.Builder schema at #{inspect(path)}: #{message}")

  defp require_schema!({:error, _}),
    do: raise(ArgumentError, "expected a valid object JSON Schema")

  defp type_schema!(type) when type in @types, do: %{"type" => Atom.to_string(type)}
  defp type_schema!({:array, inner}), do: %{"type" => "array", "items" => type_schema!(inner)}

  defp type_schema!(schema) when is_non_struct_map(schema),
    do: require_schema!(JSON.normalize(schema))

  defp type_schema!(_), do: invalid!(:type, "a supported type or a JSON Schema map")

  defp boolean_option!(opts, key, default) do
    value = Keyword.get(opts, key, default)
    if is_boolean(value), do: value, else: invalid!(key, "a boolean")
  end

  defp constraint!({:enum, values}, field), do: {"enum", enum_values!(values, :enum, field)}

  defp constraint!({:not_enum, values}, field),
    do: {"not", %{"enum" => enum_values!(values, :not_enum, field)}}

  defp constraint!(option, _field), do: constraint!(option)

  defp constraint!({key, value}) when key in [:minimum, :maximum] and is_number(value),
    do: {Atom.to_string(key), value}

  defp constraint!({key, _value}) when key in [:minimum, :maximum], do: invalid!(key, "a number")

  defp constraint!({key, value}) when key in [:format, :pattern] do
    if is_binary(value) and String.valid?(value),
      do: {Atom.to_string(key), value},
      else: invalid!(key, "UTF-8 text")
  end

  defp constraint!({key, value}) when is_integer(value) and value >= 0 do
    field = %{
      min_length: "minLength",
      max_length: "maxLength",
      min_items: "minItems",
      max_items: "maxItems"
    }

    {Map.fetch!(field, key), value}
  end

  defp constraint!({key, _}), do: invalid!(key, "a non-negative integer")

  defp mark_required(names, name, true), do: Enum.uniq(names ++ [name])
  defp mark_required(names, name, false), do: List.delete(names, name)

  defp describe(schema, text) do
    unless is_binary(text) and String.valid?(text) and String.trim(text) != "",
      do: invalid!(:description, "non-blank UTF-8 text")

    Map.put(object_form(schema), "description", text)
  end

  defp enum_values!(values, key, schema) do
    unless match?([_ | _], values) and not List.improper?(values) and
             Enum.all?(values, &scalar?/1),
           do: invalid!(key, "a non-empty list of JSON scalars")

    unless Enum.all?(values, &enum_type?(&1, schema)),
      do: invalid!(key, "values that match the field's declared type")

    unique(values)
  end

  defp scalar?(value) when is_binary(value), do: String.valid?(value)
  defp scalar?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp enum_type?(nil, schema), do: nullable?(schema)

  defp enum_type?(value, %{"type" => type}),
    do: Enum.any?(List.wrap(type), &matches_type?(value, &1))

  defp enum_type?(value, schema) do
    case nullable_branch(schema) do
      {_, inner} -> enum_type?(value, inner)
      nil -> true
    end
  end

  defp matches_type?(value, "string"), do: is_binary(value)
  defp matches_type?(value, "integer"), do: is_number(value) and trunc(value) == value
  defp matches_type?(value, "number"), do: is_number(value)
  defp matches_type?(value, "boolean"), do: is_boolean(value)
  defp matches_type?(_value, _type), do: false

  defp unique(values) do
    Enum.uniq_by(values, fn
      value when is_float(value) and trunc(value) == value -> trunc(value)
      value -> value
    end)
  end

  defp edit_enum(schema, values, merge) do
    values = enum_values!(values, :enum, schema)

    update_nullable(schema, fn inner ->
      inner = object_form(inner)
      Map.put(inner, "enum", merge.(Map.get(inner, "enum", []), values))
    end)
  end

  defp edit_field(%__MODULE__{schema: schema} = builder, path, fun) do
    path = path!(path)

    case update_path(schema, path, fun) do
      {:ok, schema} -> %{builder | schema: schema}
      :error -> missing_field!(path)
    end
  end

  defp update_path(schema, [], fun), do: {:ok, fun.(schema)}

  defp update_path(schema, [name | rest] = path, fun) do
    case nullable_branch(schema) do
      {index, inner} ->
        with {:ok, inner} <- update_path(inner, path, fun),
             do: {:ok, replace_branch(schema, index, inner)}

      nil ->
        case schema do
          %{"properties" => properties} when is_map_key(properties, name) ->
            with {:ok, field} <- update_path(Map.fetch!(properties, name), rest, fun),
                 do: {:ok, put_in(schema, ["properties", name], field)}

          %{"items" => items} when is_map(items) ->
            with {:ok, items} <- update_path(items, path, fun),
                 do: {:ok, %{schema | "items" => items}}

          _ ->
            :error
        end
    end
  end

  defp update_nullable(schema, fun) do
    case nullable_branch(schema) do
      {index, inner} -> replace_branch(schema, index, fun.(inner))
      nil -> fun.(schema)
    end
  end

  defp replace_branch(%{"anyOf" => alternatives} = schema, index, inner),
    do: %{schema | "anyOf" => List.replace_at(alternatives, index, inner)}

  defp nullable_branch(%{"anyOf" => [%{"type" => "null"}, inner]}), do: {1, inner}
  defp nullable_branch(%{"anyOf" => [inner, %{"type" => "null"}]}), do: {0, inner}
  defp nullable_branch(_), do: nil

  defp nullable?(%{"type" => types}) when is_list(types), do: "null" in types
  defp nullable?(%{"type" => "null"}), do: true
  defp nullable?(schema), do: not is_nil(nullable_branch(schema))

  defp object_form(true), do: %{}
  defp object_form(false), do: %{"not" => %{}}
  defp object_form(schema), do: schema

  defp path!([_ | _] = segments) do
    if List.improper?(segments), do: invalid!(:path, "a field name or a non-empty field path")
    Enum.map(segments, &name!/1)
  end

  defp path!(name), do: [name!(name)]

  defp name!(name) when is_atom(name) and not is_nil(name), do: Atom.to_string(name)

  defp name!(name) when is_binary(name) and byte_size(name) > 0 do
    if String.valid?(name), do: name, else: invalid!(:name, "an atom or a non-empty UTF-8 string")
  end

  defp name!(_), do: invalid!(:name, "an atom or a non-empty UTF-8 string")

  defp missing_field!(path),
    do: raise(ArgumentError, "unknown OutputSchema.Builder field path #{inspect(path)}")

  @spec invalid!(atom(), String.t()) :: no_return()
  defp invalid!(key, expected), do: Options.invalid!("OutputSchema.Builder", key, expected)
end
