defmodule ExAgent.OutputRepair.Scanner do
  @moduledoc false

  alias ExAgent.Tool.JSON

  @whitespace [?\s, ?\t, ?\r, ?\n]

  def decode(raw) do
    with {:ok, raw, kinds} <- input(raw),
         {:ok, <<?{, rest::binary>> = start} <- object_start(raw),
         scan = %{size: byte_size(raw), comments: comment_index(raw), kinds: kinds},
         {:ok, tail, body, pointers, scan} <- members(rest, ?}, 0, [], %{}, scan),
         :none <- object_start(tail),
         {:ok, data} when is_map(data) <- JSON.decode_unique(IO.iodata_to_binary(body)) do
      kinds =
        raw
        |> before(start)
        |> discarded_kinds(scan.kinds)
        |> then(&discarded_kinds(tail, &1))

      {:ok, data, kinds, pointers}
    else
      _ -> :error
    end
  end

  def preview_prefix(raw) do
    with {:ok, raw, _kinds} <- input(raw),
         {:ok, <<?{, rest::binary>> = object} <- object_start(raw) do
      clean_prefix(rest, object, [], [?}])
    else
      _ -> :error
    end
  end

  defp input(raw) do
    {raw, kinds} = strip_bom(raw)

    case spaces(raw) do
      <<"<think>", block::binary>> ->
        case :binary.match(block, "</think>") do
          {offset, length} ->
            {:ok, drop(block, offset + length), Map.put(kinds, :leading_think_block, true)}

          :nomatch ->
            :error
        end

      _ ->
        {:ok, raw, kinds}
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, text::binary>>), do: {text, %{bom: true}}
  defp strip_bom(text), do: {text, %{}}

  # Both consumers skip leading prose and arrays without objects. A nested
  # object in a surrounding array leaves the intended result ambiguous.
  defp object_start(<<>>), do: :none
  defp object_start(<<?{, _::binary>> = object), do: {:ok, object}

  defp object_start(<<?[, rest::binary>>) do
    with {:ok, tail} <- skip_array(rest, 1), do: object_start(tail)
  end

  defp object_start(<<byte, _::binary>>) when byte in [?}, ?]], do: :error
  defp object_start(<<_byte, rest::binary>>), do: object_start(rest)

  defp skip_array(<<>>, _), do: :error
  defp skip_array(<<?], tail::binary>>, 1), do: {:ok, tail}
  defp skip_array(<<?], tail::binary>>, depth), do: skip_array(tail, depth - 1)
  defp skip_array(<<?[, tail::binary>>, depth), do: skip_array(tail, depth + 1)
  defp skip_array(<<byte, _::binary>>, _) when byte in [?{, ?}], do: :error

  defp skip_array(<<?", tail::binary>>, depth) do
    with {:ok, rest} <- skip_string(tail), do: skip_array(rest, depth)
  end

  defp skip_array(<<_byte, tail::binary>>, depth), do: skip_array(tail, depth)

  defp skip_string(<<>>), do: :error
  defp skip_string(<<?", tail::binary>>), do: {:ok, tail}
  defp skip_string(<<?\\, _escaped, tail::binary>>), do: skip_string(tail)
  defp skip_string(<<_byte, tail::binary>>), do: skip_string(tail)

  # The prefix keeps literal strings as supplied, including an unfinished
  # string. Replace comments with whitespace to preserve token boundaries.
  defp clean_prefix(<<>>, segment, pieces, _), do: prefix_bytes(pieces, segment)

  defp clean_prefix(<<close, rest::binary>>, segment, pieces, [close]) do
    if object_start(rest) == :none, do: prefix_bytes(pieces, before(segment, rest)), else: :error
  end

  defp clean_prefix(<<close, rest::binary>>, segment, pieces, [close | closes]),
    do: clean_prefix(rest, segment, pieces, closes)

  defp clean_prefix(<<byte, _::binary>>, _, _, _) when byte in [?}, ?]], do: :error

  defp clean_prefix(<<?{, rest::binary>>, segment, pieces, closes),
    do: clean_prefix(rest, segment, pieces, [?} | closes])

  defp clean_prefix(<<?[, rest::binary>>, segment, pieces, closes),
    do: clean_prefix(rest, segment, pieces, [?] | closes])

  defp clean_prefix(<<?", rest::binary>>, segment, pieces, closes) do
    case skip_string(rest) do
      {:ok, tail} -> clean_prefix(tail, segment, pieces, closes)
      :error -> prefix_bytes(pieces, segment)
    end
  end

  defp clean_prefix(<<"//", rest::binary>> = comment, segment, pieces, closes),
    do: skip_prefix_comment(comment, rest, "\n", segment, pieces, closes)

  defp clean_prefix(<<"/*", rest::binary>> = comment, segment, pieces, closes),
    do: skip_prefix_comment(comment, rest, "*/", segment, pieces, closes)

  defp clean_prefix(<<_byte, rest::binary>>, segment, pieces, closes),
    do: clean_prefix(rest, segment, pieces, closes)

  defp skip_prefix_comment(comment, rest, terminator, segment, pieces, closes) do
    pieces = [" ", before(segment, comment) | pieces]

    case :binary.match(rest, terminator) do
      {offset, size} ->
        tail = drop(rest, offset + size)
        clean_prefix(tail, tail, pieces, closes)

      :nomatch ->
        prefix_bytes(pieces, "")
    end
  end

  defp prefix_bytes(pieces, tail), do: {:ok, IO.iodata_to_binary(Enum.reverse(pieces, [tail]))}

  defp discarded_kinds(text, kinds) do
    if :binary.match(text, "```") == :nomatch do
      if String.trim(text) == "", do: kinds, else: Map.put(kinds, :surrounding_text, true)
    else
      kinds = Map.put(kinds, :markdown_fence, true)

      if text |> String.split("\n") |> Enum.any?(&prose_line?/1),
        do: Map.put(kinds, :surrounding_text, true),
        else: kinds
    end
  end

  defp prose_line?(line) do
    case String.trim_leading(line) do
      "```" <> _ -> false
      "" -> false
      _ -> true
    end
  end

  # The object/array grammar fixes each member's position as it is read. A
  # repaired string leaves a leaf in a trie of JSON Pointer segments, sharing
  # the ancestors of other repaired values. No wire keys are repurposed.
  defp members(text, close, index, parts, pointers, scan) do
    case take_trivia(text, scan) do
      {:ok, <<^close, tail::binary>>, scan, _} ->
        scan = if index == 0, do: scan, else: mark(scan, :trailing_comma)
        end_collection(tail, close, parts, pointers, scan)

      {:ok, input, scan, _} ->
        with {:ok, tail, piece, path, scan} <- member(input, close, index, scan),
             {:ok, tail, scan, _} <- take_trivia(tail, scan) do
          parts = [piece | parts]
          pointers = if path, do: Map.put(pointers, elem(path, 0), elem(path, 1)), else: pointers

          case tail do
            <<^close, tail::binary>> -> end_collection(tail, close, parts, pointers, scan)
            <<?,, tail::binary>> -> members(tail, close, index + 1, parts, pointers, scan)
            _ -> :error
          end
        end

      :error ->
        :error
    end
  end

  defp end_collection(tail, close, parts, pointers, scan) do
    open = if close == ?}, do: ?{, else: ?[
    path = if map_size(pointers) > 0, do: pointers
    {:ok, tail, [open, Enum.intersperse(Enum.reverse(parts), ?,), close], path, scan}
  end

  defp member(<<?", _::binary>> = input, ?}, _index, scan) do
    with {:ok, tail, key, nil, scan} <- string(input, :key, scan),
         {:ok, <<?:, tail::binary>>, scan, _} <- take_trivia(tail, scan),
         {:ok, input, scan, comments?} <- take_trivia(tail, scan),
         {:ok, tail, value, path, scan} <- value(input, not comments?, scan),
         {:ok, path} <- key_path(key, path) do
      {:ok, tail, [key, ?:, value], path, scan}
    else
      _ -> :error
    end
  end

  defp member(input, ?], index, scan) do
    with {:ok, tail, value, path, scan} <- value(input, false, scan),
         do: {:ok, tail, value, if(path, do: {index, path}), scan}
  end

  defp member(_, _, _, _), do: :error

  defp key_path(_key, nil), do: {:ok, nil}

  defp key_path(key, path) do
    with {:ok, key} when is_binary(key) <- JSON.decode_unique(IO.iodata_to_binary(key)),
         do: {:ok, {key, path}}
  end

  defp value(<<?{, tail::binary>>, _, scan), do: members(tail, ?}, 0, [], %{}, scan)
  defp value(<<?[, tail::binary>>, _, scan), do: members(tail, ?], 0, [], %{}, scan)
  defp value(<<?", _::binary>> = text, quotes?, scan), do: string(text, quotes?, scan)

  defp value(text, _, scan) do
    tail = bare_tail(text)

    if byte_size(tail) < byte_size(text),
      do: {:ok, tail, before(text, tail), nil, scan},
      else: :error
  end

  defp bare_tail(<<byte, _::binary>> = tail)
       when byte in @whitespace or byte in [?{, ?}, ?[, ?], ?", ?,, ?:, ?/],
       do: tail

  defp bare_tail(<<_byte, tail::binary>>), do: bare_tail(tail)
  defp bare_tail(<<>>), do: <<>>

  defp string(<<?", text::binary>>, quotes?, scan),
    do: string(text, text, [], quotes?, 0, ?", scan)

  defp string(<<?", tail::binary>> = quote, segment, pieces, quotes?, count, previous, scan) do
    boundary = if quotes? == true, do: quote_boundary(tail, count, scan), else: :close

    case boundary do
      :close when rem(count, 2) == 0 ->
        text = [?", Enum.reverse(pieces, [before(segment, quote), ?"])]

        if count == 0,
          do: {:ok, tail, text, nil, scan},
          else: {:ok, tail, text, :repaired, mark(scan, :unescaped_quotes)}

      :interior when previous not in [?,, ?:, ?{, ?[] ->
        pieces = ["\\\"", before(segment, quote) | pieces]
        string(tail, tail, pieces, true, count + 1, ?", scan)

      _ ->
        :error
    end
  end

  defp string(<<?\\, escaped, tail::binary>>, segment, pieces, quotes?, count, _previous, scan),
    do: string(tail, segment, pieces, quotes?, count, escaped, scan)

  defp string(<<byte, _::binary>>, _segment, _pieces, :key, _count, _previous, _scan)
       when byte in [?\n, ?\r, ?\t],
       do: :error

  defp string(<<byte, tail::binary>> = control, segment, pieces, _quotes?, count, previous, scan)
       when byte in [?\n, ?\r, ?\t] do
    if count == 0 do
      pieces = [escape_control(byte), before(segment, control) | pieces]
      string(tail, tail, pieces, false, 0, previous, mark(scan, :unescaped_control_chars))
    else
      :error
    end
  end

  defp string(<<byte, tail::binary>>, segment, pieces, quotes?, count, previous, scan) do
    previous = if byte == ?\s, do: previous, else: byte
    string(tail, segment, pieces, quotes?, count, previous, scan)
  end

  defp string(<<>>, _, _, _, _, _, _), do: :error

  defp escape_control(?\n), do: "\\n"
  defp escape_control(?\r), do: "\\r"
  defp escape_control(?\t), do: "\\t"

  # The first structural closing candidate ends the value. Never search past
  # it after an odd number of interior quotes. A trailing comma may close an
  # ordinary string, while a repaired quote span needs the stronger boundary.
  defp quote_boundary(text, count, scan) do
    case trivia(text, scan) do
      {:ok, <<close, _::binary>>, _} when close in [?}, ?]] ->
        :close

      {:ok, <<?,, tail::binary>>, _} ->
        case trivia(tail, scan) do
          {:ok, <<?", _::binary>>, _} ->
            :close

          {:ok, <<close, _::binary>>, _} when close in [?}, ?]] ->
            if count == 0, do: :close, else: :error

          _ ->
            :interior
        end

      {:ok, <<byte, _::binary>>, _} when byte in [?:, ?", ?{, ?[] ->
        :error

      _ ->
        :interior
    end
  end

  defp take_trivia(text, scan) do
    with {:ok, tail, comments?} <- trivia(text, scan) do
      scan = if comments?, do: mark(scan, :comments), else: scan
      {:ok, tail, scan, comments?}
    end
  end

  defp trivia(text, scan) do
    case spaces(text) do
      <<?/, marker, _::binary>> = tail when marker in [?/, ?*] ->
        start = scan.size - byte_size(tail)

        case scan.comments[start] do
          nil -> :error
          offset -> {:ok, drop(tail, offset - start), true}
        end

      tail ->
        {:ok, tail, false}
    end
  end

  defp spaces(<<byte, tail::binary>>) when byte in @whitespace, do: spaces(tail)
  defp spaces(tail), do: tail

  # Quotes inside possible comments can cause overlapping lookahead. Index
  # each comment's next token in a single backwards pass so no quote rescans
  # its body. The two previous positions also exclude a terminator overlapping
  # its own opener, as in /*/.
  defp comment_index(raw) do
    if :binary.match(raw, ["//", "/*"]) == :nomatch do
      %{}
    else
      eof = byte_size(raw)
      index_comments(raw, eof - 1, nil, {eof, eof}, eof, {nil, nil}, %{})
    end
  end

  defp index_comments(_, -1, _, _, _, _, index), do: index

  defp index_comments(
         raw,
         pos,
         following,
         {next, after_next},
         line,
         {block, after_next_block},
         index
       ) do
    byte = :binary.at(raw, pos)

    {token, index} =
      case {byte, following} do
        {?/, ?/} -> {line, Map.put(index, pos, line)}
        {?/, ?*} -> {after_next_block, Map.put(index, pos, after_next_block)}
        {white, _} when white in @whitespace -> {next, index}
        _ -> {pos, index}
      end

    line = if byte == ?\n, do: next, else: line
    close = if byte == ?* and following == ?/, do: after_next, else: block
    index_comments(raw, pos - 1, byte, {token, next}, line, {close, block}, index)
  end

  defp mark(scan, kind), do: %{scan | kinds: Map.put(scan.kinds, kind, true)}
  defp before(binary, tail), do: binary_part(binary, 0, byte_size(binary) - byte_size(tail))
  defp drop(binary, size), do: binary_part(binary, size, byte_size(binary) - size)
end
