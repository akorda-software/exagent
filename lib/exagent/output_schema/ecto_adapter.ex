if Code.ensure_loaded?(Ecto) do
  defmodule ExAgent.OutputSchema.EctoAdapter do
    @moduledoc false
    alias Ecto.Changeset

    def dump(output), do: Ecto.embedded_dump(output, :json)

    # Resolve source collisions in the same order as Ecto.embedded_dump/2.
    # Keep raw field values here. Each value is dumped as the budget permits.
    def projection_fields(%module{} = output) do
      Enum.reduce(module.__schema__(:dump), %{}, fn {field, {source, type, _writable}}, fields ->
        Map.put(fields, source, {type, Map.get(output, field)})
      end)
    end

    def project_field({{:parameterized, {Ecto.Embedded, _}} = type, value})
        when not is_nil(value) do
      # Verify the related struct and cardinality before handing each embed
      # back to JSON projection, where its own encoder takes precedence.
      {:ok, ^value} = Ecto.Type.cast(type, value)
      {:value, value}
    end

    def project_field({type, %_{} = value}) do
      case Jason.Encoder.impl_for(value) do
        Jason.Encoder.Any -> project_type(type, value)
        _ -> {:value, value}
      end
    end

    def project_field({type, value}), do: project_type(type, value)

    defp project_type({:array, item} = type, values) when is_list(values) do
      case Ecto.Type.embed_as(type, :json) do
        :dump -> {:array, Stream.map(values, &{item, &1})}
        :self -> {:value, values}
      end
    end

    defp project_type({:map, item} = type, values) when is_non_struct_map(values) do
      case Ecto.Type.embed_as(type, :json) do
        :dump -> {:object, Stream.map(values, fn {key, value} -> {key, {item, value}} end)}
        :self -> {:value, values}
      end
    end

    defp project_type(type, value) do
      {:ok, dumped} = Ecto.Type.embedded_dump(type, value, :json)
      {:value, dumped}
    end

    # Only fields offered to the model (`props`, the normalized JSON schema
    # properties) are cast, virtuals included; no validators run.
    def cast_partial(module, props, attrs) do
      changeset = partial_changeset(struct(module), attrs, props)

      if changeset.valid? and
           Enum.any?(Map.keys(attrs), &Map.has_key?(props, &1)),
         do: {:ok, Changeset.apply_changes(changeset)}
    catch
      _, _ -> nil
    end

    defp partial_changeset(%module{} = source, attrs, props) do
      embeds = module.__schema__(:embeds)

      virtuals =
        Enum.filter(module.__schema__(:virtual_fields), &Map.has_key?(props, Atom.to_string(&1)))

      scalars = (module.__schema__(:fields) -- embeds) ++ virtuals

      Enum.reduce(embeds, Changeset.cast(source, attrs, scalars), fn field, changeset ->
        children = embed_properties(props[Atom.to_string(field)])
        Changeset.cast_embed(changeset, field, with: &partial_changeset(&1, &2, children))
      end)
    end

    defp embed_properties(%{"anyOf" => [schema | _]}), do: embed_properties(schema)
    defp embed_properties(%{"items" => schema}), do: embed_properties(schema)
    defp embed_properties(%{"properties" => props}), do: props
    defp embed_properties(%{anyOf: [schema | _]}), do: embed_properties(schema)
    defp embed_properties(%{items: schema}), do: embed_properties(schema)
    defp embed_properties(%{properties: props}), do: props
    defp embed_properties(_), do: %{}

    # embedded_dump omits virtuals. Only fields offered to the model are cast,
    # so a changed virtual is model data. Host-only defaults stay private.
    def preview_dump(output), do: add_virtual_changes(output, dump(output))

    defp add_virtual_changes(%module{} = output, dumped) do
      defaults = struct(module)

      dumped =
        Enum.reduce(module.__schema__(:virtual_fields), dumped, fn field, acc ->
          if Map.fetch!(output, field) !== Map.fetch!(defaults, field) do
            {:ok, value} =
              Ecto.Type.embedded_dump(
                module.__schema__(:virtual_type, field),
                Map.fetch!(output, field),
                :json
              )

            Map.put(acc, field, value)
          else
            acc
          end
        end)

      Enum.reduce(module.__schema__(:embeds), dumped, fn field, acc ->
        key = module.__schema__(:field_source, field)
        Map.update!(acc, key, &add_virtual_changes(Map.fetch!(output, field), &1))
      end)
    end

    defp add_virtual_changes(values, dumped) when is_list(values),
      do: Enum.zip_with(values, dumped, &add_virtual_changes/2)

    defp add_virtual_changes(nil, dumped), do: dumped

    def field_descriptions?(mod), do: field_convention?(mod, :exagent_field_descriptions, %{})
    def field_aliases?(mod), do: field_convention?(mod, :exagent_field_aliases, %{})

    defp field_convention?(mod, callback, seen) do
      if Map.has_key?(seen, mod) or not Code.ensure_loaded?(mod) do
        false
      else
        seen = Map.put(seen, mod, true)

        function_exported?(mod, callback, 0) or
          Enum.any?(mod.__schema__(:embeds), fn field ->
            field_convention?(mod.__schema__(:embed, field).related, callback, seen)
          end)
      end
    end

    def field_aliases!(mod, properties) do
      fields = field_aliases!(mod, properties, read_aliases!(mod))

      embeds =
        for field <- mod.__schema__(:embeds),
            key = Atom.to_string(field),
            related = mod.__schema__(:embed, field).related,
            aliases = field_aliases!(related, embed_properties(properties[key])),
            map_size(aliases) > 0,
            into: %{},
            do: {key, aliases}

      if fields == %{} and embeds == %{}, do: %{}, else: %{fields: fields, embeds: embeds}
    end

    defp field_aliases!(mod, properties, aliases) when is_non_struct_map(aliases) do
      Enum.reduce(aliases, %{}, fn {field, names}, index ->
        unless is_atom(field) and Map.has_key?(properties, Atom.to_string(field)) do
          invalid_aliases!(mod, "must use offered atom fields, got #{inspect(field)}")
        end

        unless match?([_ | _], names) and not List.improper?(names) do
          invalid_aliases!(mod, "requires a non-empty list for #{inspect(field)}")
        end

        Enum.reduce(names, index, fn name, index ->
          unless is_binary(name) and String.valid?(name) and String.trim(name) != "" do
            invalid_aliases!(mod, "requires non-blank UTF-8 aliases for #{inspect(field)}")
          end

          if Map.has_key?(properties, name) or Map.has_key?(index, name) do
            invalid_aliases!(mod, "has a duplicate or canonical alias #{inspect(name)}")
          end

          Map.put(index, name, Atom.to_string(field))
        end)
      end)
    end

    defp field_aliases!(mod, _properties, _aliases),
      do: invalid_aliases!(mod, "must return a map")

    defp read_aliases!(mod) do
      if function_exported?(mod, :exagent_field_aliases, 0),
        do: mod.exagent_field_aliases(),
        else: %{}
    rescue
      _ -> invalid_aliases!(mod, "raised while reading field aliases")
    catch
      kind, _ -> invalid_aliases!(mod, "failed while reading field aliases (#{kind})")
    end

    defp invalid_aliases!(mod, message),
      do: raise(ArgumentError, "#{inspect(mod)}.exagent_field_aliases/0 #{message}")

    def json_schema(mod) do
      changeset = apply_changeset(struct(mod), %{})
      required = changeset.required |> Enum.uniq() |> Enum.map(&Atom.to_string/1)

      required_virtuals =
        Enum.filter(mod.__schema__(:virtual_fields), &(&1 in changeset.required))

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

      %{type: "object", properties: describe_fields(mod, properties), required: required}
    end

    defp describe_fields(mod, properties) do
      descriptions =
        if function_exported?(mod, :exagent_field_descriptions, 0),
          do: read_descriptions!(mod),
          else: %{}

      unless is_non_struct_map(descriptions) do
        invalid_descriptions!(mod, "must return a map")
      end

      Enum.reduce(descriptions, properties, fn {field, text}, properties ->
        unless is_atom(field) and Map.has_key?(properties, Atom.to_string(field)) do
          invalid_descriptions!(mod, "must use offered atom fields, got #{inspect(field)}")
        end

        unless is_binary(text) and String.valid?(text) and String.trim(text) != "" do
          invalid_descriptions!(mod, "requires non-empty UTF-8 text for #{inspect(field)}")
        end

        Map.update!(properties, Atom.to_string(field), &Map.put(&1, :description, text))
      end)
    end

    defp read_descriptions!(mod) do
      mod.exagent_field_descriptions()
    rescue
      _ -> invalid_descriptions!(mod, "raised while reading field descriptions")
    catch
      kind, _ -> invalid_descriptions!(mod, "failed while reading field descriptions (#{kind})")
    end

    defp invalid_descriptions!(mod, message),
      do: raise(ArgumentError, "#{inspect(mod)}.exagent_field_descriptions/0 #{message}")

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

        changeset =
          source |> Changeset.cast(data, scalars) |> Changeset.validate_required(scalars)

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
      |> Changeset.add_error(
        :__changeset__,
        "schema changeset raised: #{Exception.message(error)}"
      )
    rescue
      _ ->
        source
        |> Changeset.change()
        |> Changeset.add_error(
          :__changeset__,
          "could not cast output. Check field names and types"
        )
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
end
