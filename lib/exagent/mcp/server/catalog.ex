defmodule ExAgent.MCP.Server.Catalog do
  @moduledoc false
  alias ExAgent.{Options, Retention}
  alias ExAgent.MCP.Modern

  def new!(kind, definitions, limit) when is_list(definitions) do
    {specs, values} =
      Enum.map_reduce(definitions, %{}, fn definition, values ->
        {key, spec, result} = entry!(kind, definition)
        check!(not Map.has_key?(values, key), kind)
        fits!(result, limit)
        {spec, Map.put(values, key, result)}
      end)

    {pages!(kind, specs, limit), values}
  end

  def new!(kind, _, _), do: invalid!(kind)

  def pages!(kind, specs, limit) do
    size = length(specs)

    Enum.with_index(specs, 1)
    |> Enum.each(fn {spec, next} -> fits!(page(kind, [spec], next, size), limit) end)

    List.to_tuple(specs)
  end

  def list(kind, specs, params, id, page_size, limit, phase) do
    size = tuple_size(specs)

    case offset(Map.fetch(params, "cursor"), size) do
      {:ok, offset} ->
        stop = min(size, offset + page_size)

        {items, next, _bytes} =
          Enum.reduce_while(offset..(stop - 1)//1, {[], offset, 0}, fn i,
                                                                       {acc, _, bytes} = prev ->
            spec = elem(specs, i)
            single = success(id, page(kind, [spec], i + 1, size), phase, true)

            if Retention.bytes(single) + bytes <= limit do
              {:cont, {[spec | acc], i + 1, bytes + Retention.bytes(spec) - 1}}
            else
              {:halt, prev}
            end
          end)

        result = success(id, page(kind, Enum.reverse(items), next, size), phase, true)

        if (next > offset or size == 0) and Retention.bytes(result) <= limit,
          do: result,
          else: ExAgent.MCP.Server.error(id, -32602, "Request ID exceeds discovery page budget")

      :error ->
        ExAgent.MCP.Server.error(id, -32602, "Invalid cursor")
    end
  end

  def fetch(kind, values, params, id, limit, phase) do
    key = if kind == :resources, do: params["uri"], else: params["name"]
    valid = is_binary(key) and (kind == :resources or Map.get(params, "arguments", %{}) == %{})

    case valid && Map.fetch(values, key) do
      {:ok, result} ->
        response = success(id, result, phase, kind == :resources)

        if Retention.bytes(response) <= limit,
          do: response,
          else: ExAgent.MCP.Server.error(id, -32602, "Response exceeds budget")

      :error when kind == :resources and phase == :stateless ->
        ExAgent.MCP.Server.error(id, -32602, "Resource not found")

      :error when kind == :resources ->
        ExAgent.MCP.Server.error(id, -32002, "Resource not found")

      false when kind == :resources ->
        ExAgent.MCP.Server.error(id, -32602, "Invalid resource URI")

      _ ->
        ExAgent.MCP.Server.error(id, -32602, "Unknown prompt or invalid arguments")
    end
  end

  defp entry!(:resources, %{uri: uri, name: name, text: text} = resource) do
    mime = Map.get(resource, :mime_type, "text/plain")

    check!(
      Map.keys(resource) -- [:uri, :name, :text, :mime_type] == [] and
        label?(uri) and match?({:ok, %URI{scheme: s}} when is_binary(s), URI.new(uri)) and
        label?(name) and label?(mime) and text?(text),
      :resources
    )

    uri = Retention.detach_binary(uri)
    name = Retention.detach_binary(name)
    mime = Retention.detach_binary(mime)
    text = Retention.detach_binary(text)
    spec = %{"name" => name, "uri" => uri, "mimeType" => mime}
    {uri, spec, %{"contents" => [%{"uri" => uri, "mimeType" => mime, "text" => text}]}}
  end

  defp entry!(:prompts, %{name: name, messages: messages} = prompt) do
    check!(
      map_size(prompt) == 2 and label?(name) and is_list(messages) and messages != [],
      :prompts
    )

    messages =
      Enum.map(messages, fn
        %{role: role, text: text} = msg
        when role in ["user", "assistant"] and map_size(msg) == 2 ->
          check!(text?(text), :prompts)

          %{
            "role" => Retention.detach_binary(role),
            "content" => %{"type" => "text", "text" => Retention.detach_binary(text)}
          }

        _ ->
          invalid!(:prompts)
      end)

    name = Retention.detach_binary(name)
    {name, %{"name" => name}, %{"messages" => messages}}
  end

  defp entry!(kind, _), do: invalid!(kind)
  defp text?(value), do: is_binary(value) and String.valid?(value)
  defp label?(value), do: text?(value) and value != ""
  defp check!(value, kind), do: unless(value, do: invalid!(kind))

  defp invalid!(kind),
    do:
      Options.invalid!(
        "MCP.Server",
        kind,
        "a list of unique static #{kind} with valid text fields"
      )

  defp fits!(result, limit),
    do:
      Options.check!(
        Retention.bytes(success(0, result, :ready, false)) <= limit,
        "MCP.Server",
        :max_payload_bytes,
        "a budget large enough for each catalogue descriptor and result"
      )

  defp page(kind, items, next, size) do
    result = %{Atom.to_string(kind) => items}
    if next < size, do: Map.put(result, "nextCursor", Integer.to_string(next)), else: result
  end

  defp offset(:error, _), do: {:ok, 0}

  defp offset({:ok, cursor}, size) when is_binary(cursor) and byte_size(cursor) <= 12 do
    case Integer.parse(cursor) do
      {n, ""} when n > 0 and n < size -> {:ok, n}
      _ -> :error
    end
  end

  defp offset(_, _), do: :error

  defp success(id, result, phase, cacheable?) do
    result =
      case phase do
        :stateless when cacheable? -> Modern.cacheable_result(result)
        :stateless -> Modern.result(result)
        :ready -> result
      end

    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end
end
