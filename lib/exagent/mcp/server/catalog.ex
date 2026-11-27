defmodule ExAgent.MCP.Server.Catalog do
  @moduledoc false
  alias ExAgent.{Options, Retention}
  alias ExAgent.MCP.Modern

  # A 64-bit position followed by a SHA-256 checksum, with no Base64 padding.
  @cursor_placeholder Base.url_encode64(<<0::320>>, padding: false)

  def new!(kind, definitions, limit) when is_list(definitions) do
    {specs, values} =
      Enum.map_reduce(definitions, %{}, fn definition, values ->
        {key, spec, result} = entry!(kind, definition)
        check!(not Map.has_key?(values, key), kind)
        fits!(result, limit)
        {spec, Map.put(values, key, result)}
      end)

    build!(kind, specs, values, limit)
  end

  def new!(kind, _, _), do: invalid!(kind)

  def build!(kind, specs, entries, limit) do
    size = length(specs)

    Enum.with_index(specs, 1)
    |> Enum.each(fn {spec, next} -> fits!(page(kind, [spec], placeholder(next, size)), limit) end)

    specs = List.to_tuple(specs)

    %{
      kind: kind,
      specs: specs,
      entries: entries,
      selectors: MapSet.new(Map.keys(entries)),
      fingerprint: digest(specs)
    }
  end

  def authorize(policy, principal, kind, known, deadline) do
    case policy.(%{principal: principal, kind: kind, deadline: deadline}) do
      {:ok, selectors} when is_list(selectors) ->
        Enum.reduce_while(selectors, {:ok, MapSet.new()}, fn selector, {:ok, allowed} ->
          cond do
            not label?(selector) ->
              {:halt, :error}

            selector in known ->
              {:cont, {:ok, MapSet.put(allowed, Retention.detach_binary(selector))}}

            true ->
              {:cont, {:ok, allowed}}
          end
        end)

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  def lookup(%{entries: entries}, allowed, key) do
    if visible?(allowed, key), do: Map.get(entries, key)
  end

  def list(%{kind: kind} = catalogue, allowed, params, id, principal, page_size, limit, phase) do
    {specs, fingerprint} = view(catalogue, allowed)
    size = tuple_size(specs)

    scope =
      if size > 1, do: digest({:mcp_catalogue_cursor, 1, phase, kind, principal, fingerprint})

    case offset(Map.fetch(params, "cursor"), size, scope) do
      {:ok, offset} ->
        stop = min(size, offset + page_size)

        {items, next, _bytes} =
          Enum.reduce_while(offset..(stop - 1)//1, {[], offset, 0}, fn i,
                                                                       {acc, _, bytes} = prev ->
            spec = elem(specs, i)
            single = success(id, page(kind, [spec], placeholder(i + 1, size)), phase, true)

            if Retention.bytes(single) + bytes <= limit do
              {:cont, {[spec | acc], i + 1, bytes + Retention.bytes(spec) - 1}}
            else
              {:halt, prev}
            end
          end)

        cursor = if next > offset and next < size, do: cursor(next, scope)
        result = success(id, page(kind, Enum.reverse(items), cursor), phase, true)

        if (next > offset or size == 0) and Retention.bytes(result) <= limit,
          do: result,
          else: ExAgent.MCP.Server.error(id, -32602, "Request ID exceeds discovery page budget")

      :error ->
        ExAgent.MCP.Server.error(id, -32602, "Invalid cursor")
    end
  end

  def fetch(%{kind: kind} = catalogue, allowed, params, id, limit, phase) do
    key = params[key_field(kind)]
    valid = is_binary(key) and (kind == :resources or Map.get(params, "arguments", %{}) == %{})
    value = if valid, do: lookup(catalogue, allowed, key)

    cond do
      value ->
        response = success(id, value, phase, kind == :resources)

        if Retention.bytes(response) <= limit,
          do: response,
          else: ExAgent.MCP.Server.error(id, -32602, "Response exceeds budget")

      kind == :resources and not valid ->
        ExAgent.MCP.Server.error(id, -32602, "Invalid resource URI")

      kind == :resources and phase == :stateless ->
        ExAgent.MCP.Server.error(id, -32602, "Resource not found")

      kind == :resources ->
        ExAgent.MCP.Server.error(id, -32002, "Resource not found")

      true ->
        ExAgent.MCP.Server.error(id, -32602, "Unknown prompt or invalid arguments")
    end
  end

  defp view(%{specs: specs, fingerprint: fingerprint}, :all), do: {specs, fingerprint}

  defp view(%{kind: kind, specs: specs}, allowed) do
    field = key_field(kind)

    specs =
      specs
      |> Tuple.to_list()
      |> Enum.filter(&visible?(allowed, &1[field]))
      |> List.to_tuple()

    {specs, digest(specs)}
  end

  defp key_field(:resources), do: "uri"
  defp key_field(_), do: "name"

  defp visible?(:all, _), do: true
  defp visible?(allowed, key), do: MapSet.member?(allowed, key)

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

  @spec invalid!(atom()) :: no_return()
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

  defp page(kind, items, cursor) do
    result = %{Atom.to_string(kind) => items}
    if cursor, do: Map.put(result, "nextCursor", cursor), else: result
  end

  defp placeholder(next, size) when next < size, do: @cursor_placeholder
  defp placeholder(_, _), do: nil

  defp digest(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}]))

  defp cursor(offset, scope) do
    position = <<offset::64>>
    checksum = :crypto.hash(:sha256, [scope, position])
    Base.url_encode64(position <> checksum, padding: false)
  end

  defp offset(:error, _, _), do: {:ok, 0}

  defp offset({:ok, cursor}, size, scope)
       when byte_size(cursor) == byte_size(@cursor_placeholder) do
    with {:ok, <<n::64, _checksum::256>>} when n > 0 and n < size <-
           Base.url_decode64(cursor, padding: false),
         ^cursor <- cursor(n, scope),
         do: {:ok, n},
         else: (_ -> :error)
  end

  defp offset(_, _, _), do: :error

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
