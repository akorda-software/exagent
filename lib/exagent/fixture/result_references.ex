defmodule ExAgent.Fixture.ResultReferences do
  @moduledoc false
  alias ExAgent.Tool.{JSON, OutputLimit}

  # Bind only the reference in a preview header and the ref argument of the
  # two reader tools. Everything else, including lookalikes in prose, remains
  # part of the fingerprint. The extra field belongs only to the cassette.
  def request(messages) do
    Enum.map_reduce(messages, %{}, fn message, refs ->
      {parts, refs} = Enum.map_reduce(message["parts"], refs, &request_part/2)
      {%{message | "parts" => parts}, refs}
    end)
  end

  def record(response, refs),
    do: Map.update!(response, "parts", &Enum.map(&1, fn p -> bind(p, refs) end))

  def replay(response, refs) do
    live = Map.new(refs, fn {ref, index} -> {index, ref} end)

    Map.update!(response, "parts", fn parts ->
      Enum.map(parts, fn
        %{"__type__" => "tool_call", "tool_name" => name, "fixture_result_ref" => index} = part
        when name in ["read_result", "grep_result"] ->
          args = reader_args(part["args"])
          put_args(part, %{args | "ref" => Map.fetch!(live, index)})

        part ->
          part
      end)
    end)
  end

  defp request_part(%{"__type__" => "tool_return", "content" => content} = part, refs) do
    case OutputLimit.reference(content) do
      nil ->
        {part, refs}

      ref ->
        refs = Map.put_new(refs, ref, map_size(refs))
        <<"[exagent-result ", _::binary-size(32), rest::binary>> = content
        part = Map.put(part, "fixture_result_ref", refs[ref])
        {%{part | "content" => "[exagent-result" <> rest}, refs}
    end
  end

  defp request_part(part, refs), do: {bind(part, refs), refs}

  defp bind(%{"__type__" => "tool_call", "tool_name" => name} = part, refs)
       when name in ["read_result", "grep_result"] and map_size(refs) > 0 do
    with %{"ref" => ref} = args <- reader_args(part["args"]),
         {:ok, index} <- Map.fetch(refs, ref) do
      part |> put_args(%{args | "ref" => nil}) |> Map.put("fixture_result_ref", index)
    else
      _ -> part
    end
  end

  defp bind(part, _refs), do: part

  defp reader_args(args) when is_binary(args) do
    case JSON.decode_unique(args) do
      {:ok, args} -> args
      _ -> nil
    end
  end

  defp reader_args(args), do: args

  defp put_args(%{"args" => original} = part, args) when is_binary(original),
    do: %{part | "args" => Jason.encode!(args)}

  defp put_args(part, args), do: %{part | "args" => args}
end
