defmodule ExAgent.OutputSchema.Streaming do
  @moduledoc false

  alias ExAgent.{Options, OutputSchema}
  alias ExAgent.Tool.JSON

  @label "ExAgent.new :output_stream"
  @options [:stream_text_fields, :not_null]
  @restricted ~w(enum const pattern format minLength)

  def validate!(nil, _branches), do: :ok

  def validate!(opts, branches) do
    opts = Options.validate!(opts, @label, @options)
    Options.check!(branches != [], "ExAgent.new", :output_stream, "structured output")
    text = names!(opts, :stream_text_fields)
    not_null = names!(opts, :not_null)

    if text != [] or not_null != [] do
      properties = Enum.map(branches, &properties(OutputSchema.json_schema(&1.module)))

      for name <- text do
        offered = offered!(name, properties, :stream_text_fields)

        Options.check!(
          Enum.all?(offered, &text_field?/1),
          @label,
          :stream_text_fields,
          "#{inspect(name)} to be a string or nullable string without enum, const, pattern, format or minLength in its branches"
        )
      end

      for name <- not_null, do: offered!(name, properties, :not_null)
    end

    :ok
  end

  def for_schema(opts, schema) do
    if opts in [nil, []] do
      {MapSet.new(), []}
    else
      properties = properties(schema)
      text = Enum.filter(names!(opts, :stream_text_fields), &Map.has_key?(properties, &1))
      not_null = Enum.filter(names!(opts, :not_null), &Map.has_key?(properties, &1))
      {MapSet.new(text), not_null}
    end
  end

  defp names!(opts, option) do
    names = Keyword.get(opts, option, [])

    Options.check!(
      is_list(names) and not List.improper?(names) and Enum.all?(names, &field_name?/1),
      @label,
      option,
      "a list of atoms or non-empty UTF-8 field names"
    )

    names |> Enum.map(&to_string/1) |> Enum.uniq()
  end

  defp field_name?(name) when is_binary(name), do: byte_size(name) > 0 and String.valid?(name)
  defp field_name?(name), do: is_atom(name) and not is_nil(name)

  defp properties(schema) do
    case JSON.normalize(schema) do
      {:ok, %{"properties" => properties}} when is_map(properties) -> properties
      _ -> %{}
    end
  end

  defp offered!(name, properties, option) do
    offered = for branch <- properties, is_map_key(branch, name), do: Map.fetch!(branch, name)

    Options.check!(
      offered != [],
      @label,
      option,
      "#{inspect(name)} to be an offered top-level property"
    )

    offered
  end

  defp text_field?(schema) when is_map(schema),
    do: unrestricted?(schema) and text_shape?(schema)

  defp text_field?(_), do: false

  defp text_shape?(%{"type" => "string"}), do: true

  defp text_shape?(%{"type" => types}) when types in [["string", "null"], ["null", "string"]],
    do: true

  defp text_shape?(%{"anyOf" => [%{"type" => "null"} = null, %{"type" => "string"} = string]}),
    do: unrestricted?(null) and unrestricted?(string)

  defp text_shape?(%{"anyOf" => [%{"type" => "string"} = string, %{"type" => "null"} = null]}),
    do: unrestricted?(null) and unrestricted?(string)

  defp text_shape?(_), do: false

  defp unrestricted?(schema), do: Enum.all?(@restricted, &(not Map.has_key?(schema, &1)))
end
