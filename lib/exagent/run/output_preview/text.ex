defmodule ExAgent.Run.OutputPreview.Text do
  @moduledoc false

  # Find the unfinished root string in a sample. OTP still decodes the
  # complete members. Cut the unfinished value out of its input so even
  # a fragment ending inside a UTF-8 character can supply earlier fields.
  def split(<<?{, rest::binary>> = object, fields) do
    if MapSet.size(fields) > 0 do
      case member(rest, fields) do
        {:partial, name, value, content, suffix} ->
          prefix = binary_part(content, 0, byte_size(content) - byte_size(suffix))
          attrs_input = binary_part(object, 0, byte_size(object) - byte_size(value))
          {:ok, text} = Jason.decode([?", prefix, ?"], strings: :copy)
          {attrs_input, if(text != "", do: {name, text})}

        _ ->
          {object, nil}
      end
    else
      {object, nil}
    end
  catch
    _, _ -> {object, nil}
  end

  defp member(rest, fields) do
    with <<?", _::binary>> = key <- String.trim_leading(rest),
         {name, nil, tail} when is_binary(name) <- :json.decode_start(key, nil, %{}),
         <<?:, value::binary>> <- String.trim_leading(tail) do
      value = String.trim_leading(value)

      case value do
        <<?", content::binary>> ->
          if MapSet.member?(fields, name) do
            case string(content) do
              {:closed, tail} -> next_member(tail, fields)
              {:partial, suffix} -> {:partial, name, value, content, suffix}
              :error -> nil
            end
          else
            skip_value(value, fields)
          end

        _ ->
          skip_value(value, fields)
      end
    end
  end

  defp skip_value(value, fields) do
    with {_, nil, tail} <- :json.decode_start(value, nil, %{}),
         do: next_member(tail, fields)
  end

  defp next_member(tail, fields) do
    with <<?,, rest::binary>> <- String.trim_leading(tail), do: member(rest, fields)
  end

  defp string(<<>>), do: {:partial, <<>>}
  defp string(<<?", tail::binary>>), do: {:closed, tail}
  defp string(<<?\\>> = suffix), do: {:partial, suffix}

  defp string(<<?\\, escape, tail::binary>>) when escape in ~c("\\/bfnrt"), do: string(tail)

  defp string(<<?\\, ?u, tail::binary>> = suffix) do
    case unicode_escape(tail) do
      {:ok, rest} -> string(rest)
      :incomplete -> {:partial, suffix}
      :error -> :error
    end
  end

  defp string(<<?\\, _::binary>>), do: :error
  defp string(<<point::utf8, tail::binary>>) when point >= 32, do: string(tail)

  defp string(suffix) do
    case :unicode.characters_to_binary(suffix) do
      {:incomplete, "", _bytes} -> {:partial, suffix}
      _ -> :error
    end
  end

  defp unicode_escape(tail) do
    case unit(tail) do
      {:ok, high, rest} when high in 0xD800..0xDBFF -> low_surrogate(rest)
      {:ok, low, _} when low in 0xDC00..0xDFFF -> :error
      {:ok, _, rest} -> {:ok, rest}
      other -> other
    end
  end

  defp low_surrogate(<<>>), do: :incomplete
  defp low_surrogate(<<?\\>>), do: :incomplete

  defp low_surrogate(<<?\\, ?u, tail::binary>>) do
    case unit(tail) do
      {:ok, low, rest} when low in 0xDC00..0xDFFF -> {:ok, rest}
      :incomplete -> :incomplete
      _ -> :error
    end
  end

  defp low_surrogate(_), do: :error

  defp unit(tail), do: unit(tail, 0, 4)
  defp unit(tail, value, 0), do: {:ok, value, tail}
  defp unit(<<>>, _value, _left), do: :incomplete

  defp unit(<<digit, tail::binary>>, value, left) when digit in ?0..?9,
    do: unit(tail, value * 16 + digit - ?0, left - 1)

  defp unit(<<digit, tail::binary>>, value, left) when digit in ?a..?f,
    do: unit(tail, value * 16 + digit - ?a + 10, left - 1)

  defp unit(<<digit, tail::binary>>, value, left) when digit in ?A..?F,
    do: unit(tail, value * 16 + digit - ?A + 10, left - 1)

  defp unit(_, _, _), do: :error
end
