defmodule ExAgent.MCP.Routing do
  @moduledoc false

  @version "mcp-protocol-version"
  @method "mcp-method"
  @name "mcp-name"
  @param "mcp-param-"
  @prefix "=?base64?"
  @suffix "?="
  @annotation "x-mcp-header"
  @schema_maps ~w($defs definitions dependentSchemas dependencies patternProperties)
  @schema_nodes ~w(additionalItems additionalProperties allOf anyOf contains contentSchema else if items not oneOf prefixItems propertyNames then unevaluatedItems unevaluatedProperties)
  @max_safe_integer 9_007_199_254_740_991

  def reserved?(name), do: name in [@version, @method, @name] or parameter_header?(name)

  def received(headers) do
    for {key, value} <- headers, name = String.downcase(key), reserved?(name), reduce: %{} do
      acc -> Map.update(acc, name, [value], &[value | &1])
    end
  end

  def outgoing(method, params, version, declarations) do
    with {:ok, mirrored} <- parameters(declarations, Map.get(params, "arguments", %{})) do
      name =
        case outgoing_name_key(method) do
          nil -> []
          key -> [{@name, encode(Map.fetch!(params, key))}]
        end

      {:ok,
       [{@version, version}, {@method, method} | name] ++
         Enum.map(mirrored, fn {key, {_, value}} -> {key, encode(value)} end)}
    end
  end

  def check_required(headers, method) do
    with [version] when version != "" <- headers[@version],
         [^method] <- headers[@method],
         true <- plain?(version) and plain?(method),
         true <- name_header?(headers[@name], name_key(method)) do
      :ok
    else
      _ -> :header_mismatch
    end
  end

  defp name_header?(nil, nil), do: true
  defp name_header?([_], key), do: key != nil
  defp name_header?(_, _), do: false

  def check_standard(headers, method, params, version) do
    with [^version] <- headers[@version],
         true <- name_matches?(headers[@name], name_key(method), params) do
      :ok
    else
      _ -> :header_mismatch
    end
  end

  defp name_matches?(nil, nil, _), do: true

  defp name_matches?([header], key, params) do
    with name when is_binary(name) <- params[key],
         {:ok, ^name} <- decode(header),
         do: true,
         else: (_ -> false)
  end

  defp outgoing_name_key(method) when method in ["tasks/get", "tasks/cancel"], do: "taskId"
  defp outgoing_name_key(method), do: name_key(method)

  defp name_key(method) when method in ["tools/call", "prompts/get"], do: "name"
  defp name_key("resources/read"), do: "uri"
  defp name_key(_), do: nil

  def parameter_headers(headers),
    do: Map.filter(headers, fn {key, _} -> parameter_header?(key) end)

  defp parameter_header?(key), do: String.starts_with?(key, @param)

  # Traverse only JSON Schema positions. A literal such as an object in an
  # enum or default is instance data and cannot declare a routing header.
  def declarations(schema), do: scan(schema, [], %{})

  defp scan(schema, path, acc) when is_map(schema) do
    properties = Map.get(schema, "properties")
    reachable = if is_map(properties), do: Map.to_list(properties), else: []

    forbidden =
      Enum.flat_map(@schema_maps, fn key ->
        case schema[key] do
          children when is_map(children) -> Map.values(children)
          _ -> []
        end
      end) ++ Enum.flat_map(@schema_nodes, &List.wrap(schema[&1]))

    with {:ok, acc} <- declaration(schema, path, acc),
         {:ok, acc} <-
           scan_children(reachable, acc, fn {key, child}, acc ->
             scan(child, if(path, do: [key | path]), acc)
           end) do
      scan_children(forbidden, acc, &scan(&1, nil, &2))
    end
  end

  defp scan(_, _, acc), do: {:ok, acc}

  defp scan_children(children, acc, visit) do
    Enum.reduce_while(children, {:ok, acc}, fn child, {:ok, acc} ->
      case visit.(child, acc) do
        {:ok, _} = next -> {:cont, next}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp declaration(%{@annotation => suffix} = schema, path, acc) do
    type = schema["type"]

    cond do
      path in [nil, []] ->
        {:error, "place the annotation on a property reached through properties"}

      type not in ["integer", "string", "boolean"] ->
        {:error, "the property type must be string, integer or boolean"}

      not (is_binary(suffix) and Regex.match?(~r/\A[!#$%&'*+.^_\x60|~0-9A-Za-z-]+\z/, suffix)) ->
        {:error, "the annotation value must be a nonempty HTTP token suffix"}

      true ->
        name = @param <> String.downcase(suffix)

        if Map.has_key?(acc, name),
          do: {:error, "header names must be unique regardless of case"},
          else: {:ok, Map.put(acc, name, {type, Enum.reverse(path)})}
    end
  end

  defp declaration(_, _, acc), do: {:ok, acc}

  def check_parameters(headers, args, declarations) do
    with {:ok, expected} <- parameters(declarations, args),
         true <- map_size(expected) == map_size(headers),
         true <- Enum.all?(expected, &parameter_matches?(&1, headers)) do
      :ok
    else
      _ -> :header_mismatch
    end
  end

  defp parameters(declarations, args) do
    Enum.reduce_while(declarations, {:ok, %{}}, fn {header, {type, path}}, {:ok, acc} ->
      case value_at(args, path) do
        nil ->
          {:cont, {:ok, acc}}

        value ->
          case primitive(type, value) do
            {:ok, text} -> {:cont, {:ok, Map.put(acc, header, {type, text})}}
            :error -> {:halt, {:error, :invalid_request}}
          end
      end
    end)
  end

  defp value_at(value, []), do: value
  defp value_at(map, [key | rest]) when is_map(map), do: value_at(map[key], rest)
  defp value_at(_, _), do: nil

  defp primitive("string", value) when is_binary(value), do: {:ok, value}
  defp primitive("boolean", value) when is_boolean(value), do: {:ok, Atom.to_string(value)}

  defp primitive("integer", value)
       when is_number(value) and abs(value) <= @max_safe_integer and value == trunc(value),
       do: {:ok, Integer.to_string(trunc(value))}

  defp primitive(_, _), do: :error

  defp parameter_matches?({name, {type, value}}, headers) do
    with [header] <- headers[name],
         {:ok, decoded} <- decode(header) do
      decoded == value or (type == "integer" and equivalent_integer?(decoded, value))
    else
      _ -> false
    end
  end

  defp equivalent_integer?(raw, canonical) do
    case Regex.run(~r/\A(-?)0*(\d{1,16})(?:\.0+)?\z/, raw) do
      [_, sign, digits] -> sign <> digits == canonical or (digits == "0" and canonical == "0")
      _ -> false
    end
  end

  defp encode(value) do
    if sentinel?(value) or not plain?(value),
      do: @prefix <> Base.encode64(value) <> @suffix,
      else: value
  end

  defp decode(value) do
    cond do
      sentinel?(value) ->
        size = byte_size(value) - byte_size(@prefix) - byte_size(@suffix)

        with true <- size >= 0,
             encoded = binary_part(value, byte_size(@prefix), size),
             {:ok, decoded} <- Base.decode64(encoded),
             true <- String.valid?(decoded) and Base.encode64(decoded) == encoded,
             do: {:ok, decoded},
             else: (_ -> :error)

      plain?(value) ->
        {:ok, value}

      true ->
        :error
    end
  end

  defp sentinel?(value),
    do: String.starts_with?(value, @prefix) and String.ends_with?(value, @suffix)

  defp plain?(value), do: Regex.match?(~r/\A(?:[!-~](?:[\x09\x20-~]*[!-~])?)?\z/, value)
end
