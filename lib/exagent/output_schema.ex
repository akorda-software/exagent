defmodule ExAgent.OutputSchema do
  @moduledoc """
  Structured output via Ecto schemas and changesets.

  Given a module defining an `embedded_schema` and an optional `changeset/2`, this
  module:

    * **`json_schema/1`** derives the JSON Schema the model is told to produce,
      by walking the schema's fields and types (scalars, enums, arrays, maps, embedded
      schemas, datetimes).
    * **`validate/2`** builds a changeset from the model's data, applies the
      schema's validations, and returns either `{:ok, struct}` or
      `{:error, errors}` — feeding the errors back to the model for a retry.

  The convention is the standard Ecto one: a `changeset(struct, attrs)` callback.
  Its declared required fields are authoritative, including an empty list.
  Optional fields accept omission or `null` through an `anyOf` branch, keeping
  reflected non-null constraints intact. Optional `embeds_many` is the Ecto
  exception: it accepts omission or an array, not `null`. Required fields are
  not nullable. These rules apply recursively to embedded schemas. Schemas
  without a changeset cast and require scalar fields and single embeds.
  An embedded list defaults to `[]` when omitted. Its elements use the child
  schema's changeset or, if absent, the same default rules.

  Reflection inspects a changeset built with empty attributes; it cannot fully
  describe arbitrary custom or conditional validations. `validate/2` always
  runs the actual changeset and remains the final authority. Custom validators
  can use their own metadata (for example, an atom). Reusing an Ecto metadata
  shape such as `{:inclusion, values}` with a list advertises that constraint.
  Provider support
  for this JSON Schema (including `anyOf` and strict-mode restrictions) must
  be checked against the actual backend.

  `Ecto.UUID` fields and array elements advertise `format: "uuid"` as a hint
  for the model. ExAgent's local JSON Schema validator treats it as an
  annotation. Ecto handles casting and also accepts raw 16-byte binaries.

  Reflected inclusion/exclusion values retain their JSON types. Ecto.Enum schemas
  advertise the declared integer or string storage values for scalar fields
  and array elements. Inclusion/exclusion constraints on scalar enum fields
  map enum members to that same vocabulary. If a choice such as a `Decimal`
  cannot be represented as JSON data in the schema, the whole inclusion or
  exclusion rule stays in the changeset.
  A list passed to `validate_subset/3` on an array of strings, integers,
  floats, booleans or enum members constrains its items when every option
  has a corresponding JSON scalar. Ranges and custom values are checked by Ecto.
  Plain atom enums still use their string names, including boolean-named members.
  Repeated numeric limits retain the tightest bound for each JSON Schema
  keyword. Integer and float thresholds are reflected. A `:not_equal_to` value
  joins any choices excluded by `validate_exclusion/3`. A `Decimal` threshold
  is enforced by the changeset at the original precision.
  Array lengths use
  `minItems`/`maxItems`, while string lengths use `minLength`/`maxLength`, including
  exact (`:is`) bounds. Length bounds intersect across options and validation calls;
  contradictory bounds remain unsatisfiable, as in the changeset. JSON string
  lengths count Unicode codepoints. Ecto's default grapheme counting and optional
  byte counting can differ; use `count: :codepoints` when exact alignment is
  required. The real changeset remains authoritative for those count modes.
  For a `:map` field, Ecto checks the number of keys when it validates the
  response. The generated schema omits those bounds, so the model may need a retry.

  ## Example

      defmodule WeatherReport do
        use Ecto.Schema

        embedded_schema do
          field :city, :string
          field :temp_c, :float
          field :condition, Ecto.Enum, values: [:sunny, :rainy, :cloudy]
        end

        def changeset(schema, attrs) do
          schema
          |> Ecto.Changeset.cast(attrs, [:city, :temp_c, :condition])
          |> Ecto.Changeset.validate_required([:city, :temp_c])
          |> Ecto.Changeset.validate_number(:temp_c, greater_than: -100, less_than: 100)
        end
      end

      ExAgent.OutputSchema.json_schema(WeatherReport)
      # => %{type: "object", properties: %{city: %{type: "string"}, ...}, required: [...]}

      ExAgent.OutputSchema.validate(WeatherReport, %{"city" => "Madrid", "temp_c" => 22.0})
      # => {:ok, %WeatherReport{city: "Madrid", temp_c: 22.0, ...}}
  """

  alias Ecto.Changeset

  @doc "Derive a JSON Schema from an Ecto schema module."
  @spec json_schema(module()) :: map()
  def json_schema(mod) do
    changeset = apply_changeset(struct(mod), %{})
    required = changeset.required |> Enum.uniq() |> Enum.map(&Atom.to_string/1)
    required_virtuals = Enum.filter(mod.__schema__(:virtual_fields), &(&1 in changeset.required))

    properties =
      Map.new(fields(mod) ++ required_virtuals, fn field ->
        {Atom.to_string(field), type_to_schema(mod, field)}
      end)

    # Reflect changeset-level constraints (inclusion → enum, number → min/max,
    # length → minLength/maxLength) so the model can actually comply with them.
    # Without this, a `validate_inclusion(:category, [...])` is invisible to the
    # model and every structured-output call needs wasteful retries.
    properties =
      changeset
      |> merge_changeset_validations(properties)
      |> Map.new(fn {field, schema} ->
        if field in required or embeds_many?(mod, field) do
          {field, schema}
        else
          {field, %{anyOf: [schema, %{type: "null"}]}}
        end
      end)

    %{type: "object", properties: properties, required: required}
  end

  # Fold the changeset's declared validations into the per-field schemas. We run
  # the schema's changeset once (on empty data) purely to read `.validations`,
  # the metadata Ecto attaches for each validate_* call.
  defp merge_changeset_validations(changeset, properties) do
    Enum.reduce(changeset.validations, properties, fn {field, metadata}, props ->
      case Map.get(props, Atom.to_string(field)) do
        nil ->
          props

        schema ->
          type = Map.get(changeset.types, field)
          Map.put(props, Atom.to_string(field), apply_validation(metadata, schema, type))
      end
    end)
  end

  # Ecto lists validations newest first. Keep the earlier declaration's order.
  defp apply_validation(
         {:subset, values},
         %{type: "array", items: items} = schema,
         {:array, inner}
       )
       when is_list(values) do
    if Enum.all?(values, &subset_member?(inner, &1)),
      do: %{schema | items: apply_validation({:inclusion, values}, items, inner)},
      else: schema
  end

  defp apply_validation({kind, values}, schema, type)
       when kind in [:inclusion, :exclusion] and is_list(values) do
    choices = Enum.map(values, &enum_value(&1, type))

    case ExAgent.Tool.JSON.normalize(choices) do
      {:ok, _} -> apply_choices(kind, schema, choices)
      {:error, _} -> schema
    end
  end

  defp apply_validation({kind, opts}, schema, _type) when kind in [:number, :length] do
    if Keyword.keyword?(opts), do: apply_bounds(kind, opts, schema), else: schema
  end

  defp apply_validation(_metadata, schema, _type), do: schema

  defp apply_choices(:inclusion, schema, allowed) do
    Map.update(schema, :enum, allowed, fn existing ->
      Enum.filter(allowed, &enum_member?(existing, &1))
    end)
  end

  defp apply_choices(:exclusion, schema, excluded) do
    Map.update(schema, :not, %{enum: excluded}, fn %{enum: existing} ->
      %{enum: excluded ++ Enum.reject(existing, &enum_member?(excluded, &1))}
    end)
  end

  defp subset_member?(:string, value), do: is_binary(value) and String.valid?(value)
  defp subset_member?(:integer, value), do: is_integer(value)
  defp subset_member?(:float, value), do: is_float(value)
  defp subset_member?(:boolean, value), do: is_boolean(value)

  defp subset_member?({:parameterized, {Ecto.Enum, params}}, value),
    do: subset_member?({:parameterized, Ecto.Enum, params}, value)

  defp subset_member?({:parameterized, Ecto.Enum, %{mappings: mappings}}, value),
    do: is_atom(value) and Keyword.has_key?(mappings, value)

  defp subset_member?(_, _), do: false

  defp enum_member?(values, value), do: Enum.any?(values, &(&1 == value))

  defp apply_bounds(:number, opts, schema) do
    Enum.reduce(opts, schema, fn
      {_, n}, s when not is_number(n) ->
        s

      {:greater_than_or_equal_to, n}, s ->
        put_bound(s, :minimum, [n], &Enum.max/1)

      {:less_than_or_equal_to, n}, s ->
        put_bound(s, :maximum, [n], &Enum.min/1)

      {:greater_than, n}, s ->
        put_bound(s, :exclusiveMinimum, [n], &Enum.max/1)

      {:less_than, n}, s ->
        put_bound(s, :exclusiveMaximum, [n], &Enum.min/1)

      {:equal_to, n}, s ->
        s |> put_bound(:minimum, [n], &Enum.max/1) |> put_bound(:maximum, [n], &Enum.min/1)

      {:not_equal_to, n}, s ->
        apply_choices(:exclusion, s, [n])

      _, s ->
        s
    end)
  end

  defp apply_bounds(:length, opts, %{type: type} = schema)
       when type in ["string", "array"] do
    {minimum, maximum} =
      if type == "array", do: {:minItems, :maxItems}, else: {:minLength, :maxLength}

    # Ecto checks :is first, then still checks :min/:max when :is matches.
    # Acceptance is their intersection, not whichever keyword appeared last.
    schema
    |> put_bound(minimum, [opts[:min], opts[:is]], &Enum.max/1)
    |> put_bound(maximum, [opts[:max], opts[:is]], &Enum.min/1)
  end

  defp apply_bounds(:length, _opts, schema), do: schema

  defp put_bound(schema, key, values, aggregate) do
    case Enum.filter([Map.get(schema, key) | values], & &1) do
      [] -> schema
      bounds -> Map.put(schema, key, aggregate.(bounds))
    end
  end

  defp enum_value(value, {:parameterized, {Ecto.Enum, %{mappings: mappings}}})
       when is_atom(value),
       do: Keyword.get(mappings, value, Atom.to_string(value))

  defp enum_value(value, {:parameterized, Ecto.Enum, %{mappings: mappings}})
       when is_atom(value),
       do: Keyword.get(mappings, value, Atom.to_string(value))

  defp enum_value(value, _type)
       when is_atom(value) and not is_boolean(value) and not is_nil(value),
       do: Atom.to_string(value)

  defp enum_value(value, _type), do: value

  @doc """
  Validate `data` (a map, typically decoded from the model's JSON) against an
  Ecto schema, returning `{:ok, struct}` or `{:error, [error_map]}`.
  Errors in embedded records include a `:path` from the root, with string
  field names and zero-based indices for lists.

  Custom Ecto types should return `:error` or `{:error, details}` from
  `cast/1` for invalid input. If casting raises even while gathering
  diagnostics, the result contains a generic changeset error.
  """
  @spec validate(module(), map()) :: {:ok, struct()} | {:error, [map()]}
  def validate(mod, data) when is_atom(mod) and is_map(data) do
    changeset = apply_changeset(struct(mod), data)

    if changeset.valid? do
      {:ok, Changeset.apply_changes(changeset)}
    else
      case format_errors(changeset, mod, []) do
        [] -> {:error, [%{field: :__changeset__, message: "is invalid", type: nil}]}
        errors -> {:error, errors}
      end
    end
  end

  # ----- changeset application --------------------------------------------
  # A user changeset that raises on missing/unexpected input (a common
  # "assume-then-cast" style) would otherwise crash the whole run. Convert any
  # exception into a retryable validation error so the model gets a chance to
  # fix its arguments.
  defp apply_changeset(%mod{} = source, data) do
    if function_exported?(mod, :changeset, 2) do
      mod.changeset(source, data)
    else
      embeds = mod.__schema__(:embeds)
      scalars = fields(mod) -- embeds
      changeset = source |> Changeset.cast(data, scalars) |> Changeset.validate_required(scalars)

      Enum.reduce(embeds, changeset, fn field, acc ->
        required? = mod.__schema__(:embed, field).cardinality == :one
        Changeset.cast_embed(acc, field, required: required?, with: &apply_changeset/2)
      end)
    end
  rescue
    error -> changeset_error(source, data, error)
  end

  defp changeset_error(%mod{} = source, data, error) do
    source
    |> Changeset.cast(data, fields(mod) -- mod.__schema__(:embeds))
    |> Changeset.add_error(:__changeset__, "schema changeset raised: #{Exception.message(error)}")
  rescue
    _ ->
      source
      |> Changeset.change()
      |> Changeset.add_error(:__changeset__, "could not cast output. Check field names and types")
  end

  defp fields(mod), do: mod.__schema__(:fields)

  # Ecto allows nil for optional scalar fields and embeds_one, but an optional
  # embeds_many must be omitted or an array, never null (cast_embed rejects it).
  defp embeds_many?(mod, field) do
    Enum.any?(mod.__schema__(:embeds), fn embed ->
      Atom.to_string(embed) == field and mod.__schema__(:embed, embed).cardinality == :many
    end)
  end

  # ----- Ecto type -> JSON Schema -----------------------------------------
  defp type_to_schema(mod, field) do
    case mod.__schema__(:type, field) || mod.__schema__(:virtual_type, field) do
      {:parameterized, {Ecto.Enum, %{mappings: mappings}}} ->
        enum_schema(mappings)

      {:parameterized, Ecto.Enum, %{mappings: mappings}} ->
        enum_schema(mappings)

      # embeds_many / embeds_one are parameterized types in modern Ecto
      # (reported as {:parameterized, {Ecto.Embedded, %Ecto.Embedded{...}}}).
      # Without these clauses the field falls through to the catch-all and
      # derives to %{}, hiding the embedded object's structure from the model.
      {:parameterized, {Ecto.Embedded, %{cardinality: :many, related: related}}} ->
        %{type: "array", items: json_schema(related)}

      {:parameterized, {Ecto.Embedded, %{related: related}}} ->
        json_schema(related)

      {:parameterized, _, _} ->
        %{type: "string"}

      {:embed, %Ecto.Embedded{related: related}} ->
        json_schema(related)

      type ->
        ecto_type_schema(type)
    end
  end

  defp ecto_type_schema(type) when type in [:string, :binary, :binary_id], do: %{type: "string"}
  defp ecto_type_schema(Ecto.UUID), do: %{type: "string", format: "uuid"}
  defp ecto_type_schema(type) when type in [:integer, :id], do: %{type: "integer"}
  defp ecto_type_schema(:float), do: %{type: "number"}
  defp ecto_type_schema(:decimal), do: %{type: "number"}
  defp ecto_type_schema(:boolean), do: %{type: "boolean"}
  defp ecto_type_schema(:map), do: %{type: "object"}

  defp ecto_type_schema({:map, inner}) do
    case ecto_type_schema(inner) do
      value when map_size(value) == 0 -> %{type: "object"}
      value -> %{type: "object", additionalProperties: %{anyOf: [value, %{type: "null"}]}}
    end
  end

  defp ecto_type_schema({:array, inner}), do: %{type: "array", items: ecto_type_schema(inner)}
  defp ecto_type_schema(:date), do: %{type: "string", format: "date"}

  defp ecto_type_schema(type) when type in [:utc_datetime, :utc_datetime_usec],
    do: %{type: "string", format: "date-time"}

  defp ecto_type_schema(type)
       when type in [:naive_datetime, :naive_datetime_usec, :time, :time_usec],
       do: %{type: "string"}

  defp ecto_type_schema({:parameterized, {Ecto.Enum, %{mappings: mappings}}}),
    do: enum_schema(mappings)

  defp ecto_type_schema({:parameterized, Ecto.Enum, %{mappings: mappings}}),
    do: enum_schema(mappings)

  defp ecto_type_schema(_), do: %{}

  defp enum_schema(mappings) do
    values = Keyword.values(mappings)
    type = if is_integer(List.first(values)), do: "integer", else: "string"
    %{type: type, enum: values}
  end

  # ----- error formatting --------------------------------------------------
  defp format_errors(changeset, schema, path) do
    own =
      Enum.map(changeset.errors, fn {field, {message, opts}} ->
        error = %{field: field, message: interpolate(message, opts), type: opts[:validation]}
        if path == [], do: error, else: Map.put(error, :path, path ++ [Atom.to_string(field)])
      end)

    embeds =
      if function_exported?(schema, :__schema__, 1), do: schema.__schema__(:embeds), else: []

    nested =
      Enum.flat_map(embeds, fn field ->
        related = schema.__schema__(:embed, field).related
        embed_errors(changeset.changes[field], related, path ++ [Atom.to_string(field)])
      end)

    own ++ nested
  end

  defp embed_errors(%Changeset{valid?: false} = child, schema, path),
    do: format_errors(child, schema, path)

  defp embed_errors(children, schema, path) when is_list(children) do
    for {%Changeset{valid?: false} = child, index} <- Enum.with_index(children),
        error <- format_errors(child, schema, path ++ [index]),
        do: error
  end

  defp embed_errors(_, _, _), do: []

  defp interpolate(message, opts) do
    Enum.reduce(opts, message, fn
      {key, value}, acc when is_binary(value) ->
        String.replace(acc, "%{#{key}}", value)

      {key, value}, acc when is_atom(value) or is_number(value) ->
        String.replace(acc, "%{#{key}}", to_string(value))

      {:number, %Decimal{} = value}, acc ->
        String.replace(acc, "%{number}", to_string(value))

      _, acc ->
        acc
    end)
  end
end
