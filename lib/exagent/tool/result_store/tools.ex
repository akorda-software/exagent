defmodule ExAgent.Tool.ResultStore.Tools do
  @moduledoc false
  alias ExAgent.Tool
  alias ExAgent.Tool.ResultStore

  @scan_bytes 65_536
  @max_page 4096
  @max_hits 64
  @max_pattern 256
  @regex_operators String.graphemes(".^$*+?()[]{}\\")
  @reference %{"type" => "string", "pattern" => "^[0-9a-f]{32}$", "maxLength" => 32}
  @offset %{"type" => "integer", "minimum" => 0}

  def build(store) do
    [
      tool(
        store,
        "read_result",
        "Read UTF-8 text at a byte offset (default 0), up to limit bytes (4..4096, default 4096). Continue with next_offset.",
        %{"limit" => %{"type" => "integer", "minimum" => 4, "maximum" => @max_page}},
        ["ref"],
        &page/2
      ),
      tool(
        store,
        "grep_result",
        "Find a literal substring, or use mode regex for up to 16 literal alternatives (ERROR|WARN). Returns byte offsets. Continue with next_offset.",
        %{
          "pattern" => %{"type" => "string", "minLength" => 1, "maxLength" => @max_pattern},
          "mode" => %{"type" => "string", "enum" => ["literal", "regex"]},
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_hits}
        },
        ["ref", "pattern"],
        &grep/2
      )
    ]
  end

  defp tool(store, name, description, properties, required, reader) do
    Tool.new(
      name: name,
      description: description,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => Map.merge(properties, %{"ref" => @reference, "offset" => @offset}),
        "required" => required,
        "additionalProperties" => false
      },
      call:
        Tool.JSON.with_string_keys(fn ctx, args ->
          case ResultStore.read(store, ctx.run_id, args["ref"]) do
            {:ok, text} ->
              reader.(text, args)

            {:error, :expired} ->
              {:tool_error, "Result expired. Use a live reference from this run."}

            {:error, :unavailable} ->
              {:tool_error, "Result store unavailable. Try the read again later."}
          end
        end)
    )
  end

  defp page(text, args) do
    offset = Map.get(args, "offset", 0)
    limit = Map.get(args, "limit", @max_page)
    size = byte_size(text)

    if offset > size or (offset < size and :binary.at(text, offset) in 128..191) do
      {:tool_error, "Use a UTF-8 byte boundary within the result or its next_offset."}
    else
      slice = binary_part(text, offset, min(limit, size - offset))

      chunk =
        case :unicode.characters_to_binary(slice) do
          {:incomplete, valid, _} -> valid
          valid when is_binary(valid) -> valid
        end

      %{
        "text" => ExAgent.Retention.detach_binary(chunk),
        "next_offset" => cursor(offset + byte_size(chunk), size)
      }
    end
  end

  defp grep(text, args) do
    offset = Map.get(args, "offset", 0)
    limit = Map.get(args, "limit", 16)
    pattern = args["pattern"]
    size = byte_size(text)

    cond do
      offset > size ->
        {:tool_error, "Use a byte offset within the result."}

      byte_size(pattern) not in 1..@max_pattern ->
        {:tool_error, "Use a pattern of 1..256 UTF-8 bytes."}

      true ->
        with {:ok, needle} <- search_pattern(pattern, Map.get(args, "mode", "literal")) do
          stop = min(offset + @scan_bytes, size)
          {hits, next} = matches(text, needle, offset, stop, limit, [])
          %{"offsets" => Enum.reverse(hits), "next_offset" => cursor(next, size)}
        end
    end
  end

  defp search_pattern(pattern, "literal"), do: {:ok, {pattern, byte_size(pattern)}}

  # Alternation of literal strings has a bounded lookahead and a linear
  # multi-pattern search. Nothing supplied by the model enters a PCRE compiler.
  defp search_pattern(pattern, "regex") do
    terms = :binary.split(pattern, "|", [:global])

    if length(terms) <= 16 and "" not in terms and not String.contains?(pattern, @regex_operators) do
      {:ok, {:binary.compile_pattern(terms), Enum.max(Enum.map(terms, &byte_size/1))}}
    else
      {:tool_error,
       "Regex accepts 1..16 nonempty literal alternatives separated by |. Use literal mode for punctuation."}
    end
  end

  # Look ahead across the scan boundary so a match spanning two pages is visible.
  defp matches(_, _, pos, stop, left, hits) when pos >= stop or left == 0, do: {hits, pos}

  defp matches(text, {pattern, width} = needle, pos, stop, left, hits) do
    extent = min(byte_size(text), stop + width - 1) - pos

    case :binary.match(text, pattern, scope: {pos, extent}) do
      {at, n} when at < stop -> matches(text, needle, at + n, stop, left - 1, [at | hits])
      _ -> {hits, stop}
    end
  end

  defp cursor(pos, size) when pos < size, do: pos
  defp cursor(_, _), do: nil
end
