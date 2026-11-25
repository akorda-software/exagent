defmodule ExAgent.OutputSchema.Projection do
  @moduledoc false
  alias ExAgent.OutputSchema.{Adapter, Size}

  def project(output, result, ceiling \\ nil) do
    limit = get_in(result, [Access.key(:retention), Access.key(:max_payload_bytes)])
    limit = if ExAgent.Retention.limit?(limit), do: limit, else: %ExAgent{}.max_payload_bytes
    limit = if ceiling, do: min(limit, ceiling), else: limit

    {iodata, _} = encode(output, limit)
    json = IO.iodata_to_binary(iodata)

    # A custom encoder can use a shorter numeric spelling than Jason writes
    # for the decoded value. The terminal's JSON must also fit the budget.
    with {:ok, value} <- Jason.decode(json, strings: :copy),
         true <- Size.within?(value, limit) do
      {:ok, value, json}
    else
      _ -> :error
    end
  catch
    _, _ -> :error
  end

  defp encode(_value, 0), do: throw(:json_too_large)
  defp encode(map, left) when is_non_struct_map(map), do: object(map, left, &encode/2)
  defp encode(list, left) when is_list(list), do: array(list, left, &encode/2)

  defp encode(%{__struct__: Decimal, exp: exponent, coef: coefficient} = value, left)
       when is_integer(coefficient) do
    # Jason uses normal notation. Guard the expansion before formatting it.
    Size.charge(left, abs(exponent))
    Size.check_integer(coefficient, left)
    encode_leaf(value, left)
  end

  defp encode(%_{} = value, left) do
    case Adapter.ecto_dump_adapter(value) do
      nil ->
        encode_leaf(value, left)

      adapter ->
        object(adapter.projection_fields(value), left, &encode_ecto_field(adapter, &1, &2))
    end
  end

  defp encode(value, left) when is_binary(value) do
    if 2 + 6 * byte_size(value) > left, do: Size.string_budget(value, left)
    encode_leaf(value, left)
  end

  defp encode(value, left) when is_integer(value) do
    Size.check_integer(value, left)
    encode_leaf(value, left)
  end

  defp encode(value, left), do: encode_leaf(value, left)

  defp encode_ecto_field(_adapter, _field, 0), do: throw(:json_too_large)

  defp encode_ecto_field(adapter, field, left) do
    case adapter.project_field(field) do
      {:value, value} -> encode(value, left)
      {:array, values} -> array(values, left, &encode_ecto_field(adapter, &1, &2))
      {:object, fields} -> object(fields, left, &encode_ecto_field(adapter, &1, &2))
    end
  end

  defp encode_leaf(value, left) do
    # Custom Jason encoders are trusted callbacks. Measure their iodata before
    # flattening, decoding or accepting it into the projected output.
    iodata = Jason.encode_to_iodata!(value)
    {iodata, Size.charge(left, IO.iodata_length(iodata))}
  end

  defp object(fields, left, encoder) do
    {fields, left} =
      Enum.reduce(fields, {[], Size.charge(left, 2)}, fn {key, value}, {fields, left} ->
        {separator, left} = separator(fields, left)
        {key, left} = encode(key_text(key), Size.charge(left, 1))
        {value, left} = encoder.(value, left)
        {[[separator, key, ?:, value] | fields], left}
      end)

    {[?{, Enum.reverse(fields), ?}], left}
  end

  defp array(values, left, encoder) do
    {values, left} =
      Enum.reduce(values, {[], Size.charge(left, 2)}, fn value, {values, left} ->
        {separator, left} = separator(values, left)
        {value, left} = encoder.(value, left)
        {[[separator, value] | values], left}
      end)

    {[?[, Enum.reverse(values), ?]], left}
  end

  defp separator([], left), do: {[], left}
  defp separator([_ | _], left), do: {?,, Size.charge(left, 1)}

  defp key_text(key) when is_atom(key), do: Atom.to_string(key)
  defp key_text(key), do: String.Chars.to_string(key)
end
